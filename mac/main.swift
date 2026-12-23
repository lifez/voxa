import AppKit
import AVFoundation
import ApplicationServices
import ServiceManagement
import SwiftUI
import Darwin

private let shortcutModifiers: CGEventFlags = [.maskCommand, .maskShift, .maskControl, .maskAlternate]

private struct Shortcut: Codable, Equatable {
    let code: Int64
    let modifiers: UInt64
    let label: String

    func matches(_ code: Int64, _ flags: CGEventFlags) -> Bool {
        self.code == code && flags.intersection(shortcutModifiers).rawValue == modifiers
    }
}

private func configURL(_ file: String) -> URL {
    let base = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 }
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config").path
    return URL(fileURLWithPath: base).appendingPathComponent("voxa/\(file)")
}

private func writeAtomically(_ data: Data, to url: URL) throws {
    let directory = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let temporary = directory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temporary) }
    let fd = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    try handle.write(contentsOf: data)
    try handle.close()
    guard Darwin.rename(temporary.path, url.path) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}

private func readConfig() throws -> [String: Any] {
    do {
        guard let object = try JSONSerialization.jsonObject(with: Data(contentsOf: configURL("config.json"))) as? [String: Any] else {
            throw NSError(domain: "Voxa.Config", code: 1, userInfo: [NSLocalizedDescriptionKey: "config.json must contain a JSON object."])
        }
        return object
    } catch CocoaError.fileReadNoSuchFile { return [:] }
}

private func updateConfig(_ key: String, _ value: Any) throws {
    var object = try readConfig()
    object[key] = value
    try writeAtomically(JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]), to: configURL("config.json"))
}

private func comparing() -> Bool { (try? readConfig())?["compareProviders"] as? Bool ?? false }

private extension Provider {
    var keyName: String {
        switch self {
        case .elevenlabs: "ELEVENLABS_API_KEY"
        case .gemini: "GEMINI_API_KEY"
        }
    }

    static func current() -> Provider {
        ((try? readConfig())?["provider"] as? String).flatMap(Provider.init) ?? .elevenlabs
    }

    func hasKey() -> Bool {
        (try? String(contentsOf: configURL("env"), encoding: .utf8))?
            .range(of: "(?m)^\(keyName)=.+$", options: .regularExpression) != nil
    }
}

private struct VocabularyConfig {
    let url: URL
    private let original: Data?
    private let object: [String: Any]
    let terms: [String]

    init(url: URL) throws {
        self.url = url
        do { original = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { original = nil }
        if let original {
            guard let parsed = try JSONSerialization.jsonObject(with: original) as? [String: Any] else {
                throw Self.error("config.json must contain a JSON object.")
            }
            object = parsed
        } else { object = [:] }
        if let value = object["keyterms"] {
            guard let list = value as? [String] else {
                throw Self.error("Custom vocabulary in config.json must be a list of words.")
            }
            terms = list
        } else { terms = [] }
    }

    private static let whitespace = CharacterSet(charactersIn: " \t\n\r\u{000B}\u{000C}\u{00A0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}")

    static func parse(_ text: String) throws -> [String] {
        let terms = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: whitespace) }.filter { !$0.isEmpty }
        guard terms.count <= 50 else { throw error("Use at most 50 words or phrases.") }
        var seen = Set<Data>()
        for (index, term) in terms.enumerated() {
            guard term.unicodeScalars.count <= 20 else {
                throw error("Term \(index + 1) exceeds 20 Unicode characters. Thai combining marks count separately.")
            }
            guard !term.unicodeScalars.contains(where: { $0.value < 32 || (0x7F...0x9F).contains($0.value) }) else {
                throw error("Term \(index + 1) contains a control character.")
            }
            guard seen.insert(Data(term.utf8)).inserted else {
                throw error("Term \(index + 1) duplicates an earlier word or phrase.")
            }
        }
        return terms
    }

    func save(_ text: String) throws {
        let terms = try Self.parse(text)
        var latest: Data?
        do { latest = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { latest = nil }
        guard latest == original else {
            throw Self.error("Settings changed elsewhere. Cancel and reopen Custom Vocabulary to load the latest settings.")
        }
        var updated = object
        updated["keyterms"] = terms
        let data = try JSONSerialization.data(withJSONObject: updated, options: [.prettyPrinted, .sortedKeys])
        guard data.count < 65536 else { throw Self.error("config.json is too large to save.") }
        try writeAtomically(data, to: url)
    }

    private static func error(_ message: String) -> NSError {
        NSError(domain: "Voxa.Vocabulary", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

// Microphone capture lives in this app process, not the C daemon: TCC grants the app itself.
final class Voxa: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private var server: Int32 = -1
    private var osdServer: Int32 = -1
    private var osdPanel: NSPanel?
    private var osdTimer: Timer?
    private var client: Int32 = -1
    private var ownsSocket = false
    private var engine: AVAudioEngine?
    private var daemon: Process?
    private var daemonExecutable = ""
    private var eventTap: CFMachPort?
    private var holding = false
    private var togglePressed = false
    private var cancelPressed = false
    private var recording = false
    private var holdShortcut = Voxa.savedShortcut("hold", fallback: Shortcut(code: 15, modifiers: (CGEventFlags.maskCommand.rawValue | CGEventFlags.maskShift.rawValue), label: "⌘⇧R"))
    private var toggleShortcut = Voxa.savedShortcut("toggle", fallback: Shortcut(code: 32, modifiers: (CGEventFlags.maskCommand.rawValue | CGEventFlags.maskShift.rawValue), label: "⌘⇧U"))

    private static func savedShortcut(_ name: String, fallback: Shortcut) -> Shortcut {
        guard let data = UserDefaults.standard.data(forKey: "shortcut.\(name)"),
              let value = try? JSONDecoder().decode(Shortcut.self, from: data) else { return fallback }
        return value
    }
    private let commands = DispatchQueue(label: "voxa.shortcuts")
    private let writer = DispatchQueue(label: "voxa.audio.writer")
    private var item: NSStatusItem!
    private let socketURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/voxa/mic.sock")
    private let menu = NSMenu()
    private let providers = NSMenu()
    private let providerItem = NSMenuItem(title: "Speech Provider", action: nil, keyEquivalent: "")
    private let compareItem = NSMenuItem(title: "Compare Providers", action: #selector(toggleCompare), keyEquivalent: "")
    private let resultsItem = NSMenuItem(title: "Comparison Results…", action: #selector(showComparison), keyEquivalent: "")
    private var comparison: ComparisonModel?
    private var comparisonWindow: NSWindow?
    private var osdURL: URL { socketURL.deletingLastPathComponent().appendingPathComponent("osd.sock") }

    func applicationDidFinishLaunching(_ notification: Notification) {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "Voxa"
        menu.delegate = self
        menu.autoenablesItems = false
        menu.addItem(compareItem)
        menu.addItem(resultsItem)
        menu.addItem(.separator())
        providers.delegate = self
        for provider in Provider.allCases {
            let choice = NSMenuItem(title: provider.name, action: #selector(selectProvider), keyEquivalent: "")
            choice.representedObject = provider.rawValue
            providers.addItem(choice)
        }
        providerItem.submenu = providers
        menu.addItem(providerItem)
        menu.addItem(NSMenuItem(title: "Set API Key…", action: #selector(setAPIKey), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Custom Vocabulary…", action: #selector(editVocabulary), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Record Hold Shortcut…", action: #selector(recordHold), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Record Toggle Shortcut…", action: #selector(recordToggle), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Enable / Retry Shortcuts", action: #selector(enableShortcuts), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Test microphone (speak for 2 seconds)", action: #selector(testMic), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Quit Voxa", action: #selector(quit), keyEquivalent: "q"))
        item.menu = menu
        do {
            if SMAppService.mainApp.status == .notRegistered { try SMAppService.mainApp.register() }
        } catch {
            NSLog("Voxa: enable Open at Login in System Settings: %@", String(describing: error))
        }
        AVCaptureDevice.requestAccess(for: .audio) { allowed in
            DispatchQueue.main.async {
                guard allowed else {
                    self.item.button?.title = "Voxa: mic denied"
                    NSLog("Voxa: grant Microphone access to Voxa in System Settings → Privacy & Security")
                    return
                }
                do { try self.start() }
                catch { self.item.button?.title = "Voxa: error"; NSLog("Voxa: %@", String(describing: error)) }
            }
        }
    }

    private func start() throws {
        let directory = socketURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // A second instance must not replace the live instance's socket.
        if FileManager.default.fileExists(atPath: socketURL.path) {
            let probe = socket(AF_UNIX, SOCK_STREAM, 0)
            defer { close(probe) }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let capacity = MemoryLayout.size(ofValue: address.sun_path)
            socketURL.path.withCString { path in
                withUnsafeMutablePointer(to: &address.sun_path) { pointer in
                    _ = strncpy(UnsafeMutableRawPointer(pointer).assumingMemoryBound(to: CChar.self), path, capacity - 1)
                }
            }
            let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
            if connected == 0 { throw NSError(domain: "Voxa already running", code: 1) }
            try FileManager.default.removeItem(at: socketURL)
        }
        server = try openSocket(socketURL)
        ownsSocket = true
        // The status channel is separate from the raw PCM stream.
        if FileManager.default.fileExists(atPath: osdURL.path) { try FileManager.default.removeItem(at: osdURL) }
        osdServer = try openSocket(osdURL)
        DispatchQueue.global(qos: .utility).async {
            while self.osdServer >= 0 {
                let fd = accept(self.osdServer, nil, nil)
                if fd < 0 { break }
                var bytes = [UInt8]()
                var byte: UInt8 = 0
                while bytes.count < 32 && read(fd, &byte, 1) == 1 && byte != 10 { bytes.append(byte) }
                close(fd)
                if let state = String(bytes: bytes, encoding: .utf8) {
                    DispatchQueue.main.async { self.showOsd(state) }
                }
            }
        }
        signal(SIGPIPE, SIG_IGN)
        let resources = Bundle.main.resourceURL!
        let executable = resources.appendingPathComponent("bin/voxa").path
        daemonExecutable = executable
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = ["daemon"]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = URL(fileURLWithPath: executable).deletingLastPathComponent().path + ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        task.environment = env
        let log = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/voxa.log")
        if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil) }
        let output = try FileHandle(forWritingTo: log)
        output.seekToEndOfFile()
        task.standardOutput = output
        task.standardError = output
        task.terminationHandler = { process in
            DispatchQueue.main.async {
                if NSApp.isRunning { self.item.button?.title = "Voxa: daemon stopped (see log)" }
            }
        }
        try task.run()
        daemon = task
        enableShortcuts()
        DispatchQueue.global(qos: .userInitiated).async {
            while self.server >= 0 {
                let fd = accept(self.server, nil, nil)
                if fd < 0 { break }
                guard self.peerIsBundledVoxa(fd) else { close(fd); continue }
                DispatchQueue.main.async { self.connected(fd) }
                // One recording at a time. Wait for the client to disconnect before accepting another.
                var byte: UInt8 = 0
                while read(fd, &byte, 1) > 0 {}
                DispatchQueue.main.sync { self.disconnected(fd) }
                close(fd)
            }
        }
    }

    // Every process of this user can reach mic.sock, and a connection opens the microphone
    // under Voxa's own permission. Other executables must ask macOS for their own.
    private func peerIsBundledVoxa(_ fd: Int32) -> Bool {
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 else { return false }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
        let peer = URL(fileURLWithPath: String(cString: path)).resolvingSymlinksInPath()
        return peer == URL(fileURLWithPath: daemonExecutable).resolvingSymlinksInPath()
    }

    private func openSocket(_ url: URL) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "socket", code: Int(errno)) }
        do {
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            guard url.path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { throw NSError(domain: "socket path too long", code: 1) }
            let capacity = MemoryLayout.size(ofValue: address.sun_path)
            url.path.withCString { path in
                withUnsafeMutablePointer(to: &address.sun_path) { pointer in
                    _ = strncpy(UnsafeMutableRawPointer(pointer).assumingMemoryBound(to: CChar.self), path, capacity - 1)
                }
            }
            let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
            guard bound == 0, chmod(url.path, 0o600) == 0, listen(fd, 1) == 0 else { throw NSError(domain: "socket", code: Int(errno)) }
            return fd
        } catch { close(fd); throw error }
    }

    private func showOsd(_ state: String) {
        recording = state == "recording"
        if state == "hide" { osdTimer?.invalidate(); osdPanel?.orderOut(nil); return }
        let label: String
        let symbol: String
        switch state {
        case "recording": label = "Recording… (Esc)"; symbol = "●"
        case "committing": label = "Transcribing…"; symbol = "◌"
        case "done": label = "Pasted"; symbol = "✓"
        case "error": label = "Dictation failed"; symbol = "!"
        default: return
        }
        osdTimer?.invalidate()
        if osdPanel == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 205, height: 50),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.level = .statusBar
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.ignoresMouseEvents = true
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            let background = NSView(frame: NSRect(x: 0, y: 0, width: 205, height: 50))
            background.wantsLayer = true
            background.layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.97).cgColor
            background.layer?.cornerRadius = 12
            let text = NSTextField(labelWithString: "")
            text.identifier = NSUserInterfaceItemIdentifier("osdText")
            text.frame = NSRect(x: 12, y: 12, width: 181, height: 26)
            text.alignment = .center
            text.font = .boldSystemFont(ofSize: 15)
            background.addSubview(text)
            panel.contentView = background
            osdPanel = panel
        }
        if let text = osdPanel?.contentView?.subviews.first as? NSTextField {
            text.stringValue = "\(symbol)  \(label)"
            text.textColor = state == "recording" ? .systemRed : .labelColor
        }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        if let frame = screen?.visibleFrame {
            osdPanel?.setFrameOrigin(NSPoint(x: frame.midX - 102.5, y: frame.minY + 67))
        }
        osdPanel?.orderFrontRegardless()
        osdTimer = Timer.scheduledTimer(withTimeInterval: state == "done" || state == "error" ? 1.3 : 720, repeats: false) { [weak self] _ in
            self?.osdPanel?.orderOut(nil)
        }
    }

    private func connected(_ fd: Int32) {
        guard client < 0 else { close(fd); return }
        client = fd
        let audio = AVAudioEngine()
        var tapInstalled = false
        do {
            let input = audio.inputNode
            let format = input.outputFormat(forBus: 0)
            guard let pcm = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true),
                  let converter = AVAudioConverter(from: format, to: pcm) else { throw NSError(domain: "audio format", code: 1) }
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
                let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * 16000 / format.sampleRate)) + 32
                guard let output = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: capacity) else { return }
                var supplied = false
                var error: NSError?
                converter.convert(to: output, error: &error) { _, status in
                    if supplied { status.pointee = .noDataNow; return nil }
                    supplied = true
                    status.pointee = .haveData
                    return buffer
                }
                if let error { NSLog("Voxa: conversion: %@", String(describing: error)); return }
                let bytes = Int(output.frameLength) * Int(pcm.streamDescription.pointee.mBytesPerFrame)
                guard bytes > 0, let samples = output.int16ChannelData else { return }
                let data = Data(bytes: samples[0], count: bytes)
                self.writer.async { data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var offset = 0
                    while offset < raw.count {
                        let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                        if n <= 0 { break }
                        offset += n
                    }
                } }
            }
            tapInstalled = true
            try audio.start()
            engine = audio
        } catch {
            if tapInstalled { audio.inputNode.removeTap(onBus: 0) }
            audio.stop()
            audioFailure(error)
            shutdown(fd, SHUT_RDWR)
        }
    }

    private func audioFailure(_ error: Error) {
        NSLog("Voxa: microphone start failed: %@", String(describing: error))
    }

    private func disconnected(_ fd: Int32) {
        engine?.stop()
        engine?.inputNode.removeTap(onBus: 0)
        engine = nil
        writer.sync {} // Drain queued PCM before the socket is closed or its fd reused.
        if client == fd { client = -1 }
    }

    @objc private func recordHold() { recordShortcut("hold") }
    @objc private func recordToggle() { recordShortcut("toggle") }

    private func recordShortcut(_ name: String) {
        guard !holding else { return } // Keep the active hold key's release event intact.
        let current = name == "hold" ? holdShortcut : toggleShortcut
        let alert = NSAlert()
        alert.messageText = "Record \(name.capitalized) Shortcut"
        alert.informativeText = "Current: \(current.label). Press a key combination, then Save. Escape cancels. Letters need a modifier."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].isEnabled = false
        var selected: Shortcut?
        let other = name == "hold" ? toggleShortcut : holdShortcut
        if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: false) }
        NSApp.activate(ignoringOtherApps: true)
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 { NSApp.abortModal(); return nil }
            let flags = CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue)).intersection(shortcutModifiers)
            let chars = event.charactersIgnoringModifiers ?? ""
            let functionKey = chars.unicodeScalars.first.map { (0xF704...0xF726).contains($0.value) } ?? false
            guard !chars.isEmpty, flags.rawValue != 0 || functionKey else {
                alert.informativeText = "Use a modifier with letters/numbers, or press an F-key."
                return nil
            }
            let key = functionKey ? "F\(Int(chars.unicodeScalars.first!.value) - 0xF704 + 1)" : chars.uppercased()
            let label = (flags.contains(.maskControl) ? "⌃" : "") + (flags.contains(.maskAlternate) ? "⌥" : "") + (flags.contains(.maskShift) ? "⇧" : "") + (flags.contains(.maskCommand) ? "⌘" : "") + key
            let value = Shortcut(code: Int64(event.keyCode), modifiers: flags.rawValue, label: label)
            guard value.code != other.code || value.modifiers != other.modifiers else {
                alert.informativeText = "Already used by the other shortcut. Choose another."
                return nil
            }
            selected = value
            alert.informativeText = "Recorded: \(label). Press Save to apply."
            alert.buttons[0].isEnabled = true
            return nil
        }
        let response = alert.runModal()
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
        guard response == .alertFirstButtonReturn, let selected else { return }
        UserDefaults.standard.set(try? JSONEncoder().encode(selected), forKey: "shortcut.\(name)")
        if name == "hold" { holdShortcut = selected } else { toggleShortcut = selected }
    }

    @objc private func enableShortcuts() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        guard AXIsProcessTrustedWithOptions(options) else {
            item.button?.title = "Voxa: allow Accessibility"
            NSLog("Voxa: grant Accessibility to Voxa.app (not voxa-keys), then use Enable / Retry Shortcuts")
            return
        }
        if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true); item.button?.title = "Voxa"; return }
        let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue) | (CGEventMask(1) << CGEventType.keyUp.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: shortcutCallback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            item.button?.title = "Voxa: shortcuts unavailable"
            NSLog("Voxa: event tap failed; check Accessibility and Input Monitoring for Voxa.app")
            return
        }
        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        item.button?.title = "Voxa"
        NSLog("Voxa: shortcuts active")
    }

    fileprivate func shortcut(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            NSLog("Voxa: shortcut tap disabled; re-enabling")
            if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags.intersection(shortcutModifiers)
        let holdMatched = holdShortcut.matches(code, flags)
        let toggleMatched = toggleShortcut.matches(code, flags)
        let repeated = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        var command: String?
        if code == 53 && cancelPressed {
            if type == .keyUp { cancelPressed = false }
            return nil
        }
        if code == 53 && flags.isEmpty && type == .keyDown && recording && !repeated {
            cancelPressed = true; recording = false; command = "cancel"
        } else if code == holdShortcut.code && type == .keyUp && holding {
            holding = false; command = "stop"
        } else if holdMatched && type == .keyDown && !holding && !repeated {
            holding = true; command = "start"
        } else if toggleMatched && type == .keyDown && !repeated { togglePressed = true; command = "toggle" }
        if let command {
            let executable = daemonExecutable
            commands.async {
                let task = Process()
                task.executableURL = URL(fileURLWithPath: executable)
                task.arguments = [command]
                task.standardOutput = FileHandle.nullDevice
                task.standardError = FileHandle.nullDevice
                do { try task.run(); task.waitUntilExit() }
                catch { NSLog("Voxa: shortcut %@ failed: %@", command, String(describing: error)) }
            }
            return nil
        }
        if code == toggleShortcut.code && type == .keyUp && togglePressed { togglePressed = false; return nil }
        if (code == holdShortcut.code && holding && type == .keyDown) || (toggleMatched && type == .keyDown) { return nil }
        return Unmanaged.passUnretained(event)
    }

#if SHORTCUT_TEST
    func testCancelShortcut() {
        daemonExecutable = "/usr/bin/true"
        let down = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true)!
        let up = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: false)!
        down.flags = []
        up.flags = []
        assert(shortcut(.keyDown, down) != nil) // Escape belongs to the focused app while idle.
        recording = true
        down.flags = .maskCommand
        assert(shortcut(.keyDown, down) != nil)
        down.flags = []
        assert(shortcut(.keyDown, down) == nil)
        assert(!recording && cancelPressed)
        down.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        assert(shortcut(.keyDown, down) == nil)
        assert(shortcut(.keyUp, up) == nil)
        assert(!cancelPressed)
        assert(shortcut(.keyUp, up) != nil)
        commands.sync {}
    }

    func testToggleSharingHoldKey() {
        daemonExecutable = "/usr/bin/true"
        holdShortcut = Shortcut(code: 15, modifiers: CGEventFlags.maskCommand.rawValue | CGEventFlags.maskShift.rawValue, label: "⌘⇧R")
        toggleShortcut = Shortcut(code: 15, modifiers: CGEventFlags.maskAlternate.rawValue, label: "⌥R")
        let down = CGEvent(keyboardEventSource: nil, virtualKey: 15, keyDown: true)!
        let up = CGEvent(keyboardEventSource: nil, virtualKey: 15, keyDown: false)!
        down.flags = .maskAlternate
        up.flags = .maskAlternate
        assert(shortcut(.keyDown, down) == nil)
        assert(togglePressed && !holding)
        assert(shortcut(.keyUp, up) == nil)
        assert(!togglePressed)
        down.flags = [.maskCommand, .maskShift]
        assert(shortcut(.keyDown, down) == nil)
        assert(holding)
        assert(shortcut(.keyUp, up) == nil)
        assert(!holding)
        commands.sync {}
    }
#endif

    // The terminal settings can change the provider too; read it each time the submenu opens.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu == providers else {
            let comparing = comparing()
            compareItem.state = comparing ? .on : .off
            providerItem.isEnabled = !comparing
            let files = ComparisonFiles(directory: configURL(""))
            let reviews = files.reviews()
            let pending = files.dictations().filter { reviews[$0.id] == nil }.count
            resultsItem.title = pending > 0 ? "Comparison Results… (\(pending))" : "Comparison Results…"
            return
        }
        let current = Provider.current()
        for item in menu.items { item.state = item.representedObject as? String == current.rawValue ? .on : .off }
    }

    @objc private func selectProvider(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String, let provider = Provider(rawValue: name) else { return }
        do { try updateConfig("provider", provider.rawValue) }
        catch { showKeyError("Could not switch to \(provider.name): \(error.localizedDescription)"); return }
        if !provider.hasKey() { setAPIKey() }
    }

    @objc private func toggleCompare() {
        let enable = !comparing()
        if enable {
            for provider in Provider.allCases where !provider.hasKey() {
                editAPIKey(provider)
                guard provider.hasKey() else { return }
            }
        }
        do { try updateConfig("compareProviders", enable) }
        catch { showKeyError("Could not change comparison: \(error.localizedDescription)") }
    }

    @objc fileprivate func showComparison() {
        let model = comparison ?? ComparisonModel(directory: configURL(""))
        comparison = model
        if comparisonWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: ComparisonView(model: model).frame(minWidth: 480, minHeight: 420)))
            window.title = "Comparison Results"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 640, height: 620))
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            comparisonWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        comparisonWindow?.makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) { comparison?.reload() }

    @objc fileprivate func editVocabulary() {
        let url = configURL("config.json")
        NSApp.activate(ignoringOtherApps: true)
        do {
            let config = try VocabularyConfig(url: url)
            let alert = NSAlert()
            alert.messageText = "Custom Vocabulary"
            let instructions = "One word or phrase per line. Add a line to add a term; delete a line to remove it. Blank lines are ignored.\n\nUp to 50 terms, 20 Unicode characters each. Saved terms apply to the next recording.\n\nThese are hints, not guaranteed replacements. Terms are sent to your speech provider; ElevenLabs charges extra for them."
            alert.informativeText = instructions
            alert.addButton(withTitle: "Save")
            alert.addButton(withTitle: "Cancel")
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 240))
            scroll.hasVerticalScroller = true
            scroll.borderType = .bezelBorder
            let editor = NSTextView(frame: scroll.bounds)
            editor.isRichText = false
            editor.isAutomaticQuoteSubstitutionEnabled = false
            editor.isAutomaticDashSubstitutionEnabled = false
            editor.isAutomaticTextReplacementEnabled = false
            editor.isAutomaticSpellingCorrectionEnabled = false
            editor.font = .systemFont(ofSize: 14)
            editor.textContainerInset = NSSize(width: 8, height: 8)
            editor.isVerticallyResizable = true
            editor.autoresizingMask = [.width]
            editor.textContainer?.widthTracksTextView = true
            editor.string = config.terms.joined(separator: "\n")
            editor.setAccessibilityLabel("Custom words and phrases, one per line")
            scroll.documentView = editor
            alert.accessoryView = scroll
            alert.window.initialFirstResponder = editor
            while alert.runModal() == .alertFirstButtonReturn {
                do { try config.save(editor.string); return }
                catch {
                    alert.informativeText = "Could not save: \(error.localizedDescription)\n\n\(instructions)"
                }
            }
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Could Not Open Custom Vocabulary"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    @objc private func setAPIKey() { editAPIKey(.current()) }

    private func editAPIKey(_ provider: Provider) {
        let path = configURL("env")
        let hasKey = provider.hasKey()
        let alert = NSAlert()
        alert.messageText = "\(provider.name) API Key"
        alert.informativeText = "Enter 1–5 keys separated by commas. \(hasKey ? "Leave blank to keep saved keys." : "Enter a key to start dictating.")"
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "key1, key2, key3"
        alert.accessoryView = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let key = field.stringValue
        if key.isEmpty && hasKey { return }
        let keys = key.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard keys.count <= 5, keys.allSatisfy({ !$0.isEmpty && $0.range(of: #"^[A-Za-z0-9._~-]+$"#, options: .regularExpression) != nil }) else {
            showKeyError("Enter 1–5 valid API keys separated by commas.")
            return
        }
        // Keep the other provider's keys so switching back needs no re-entry.
        let line = "\(provider.keyName)=\(keys.joined(separator: ","))"
        var replaced = false
        var lines: [String] = ((try? String(contentsOf: path, encoding: .utf8)) ?? "").components(separatedBy: "\n").filter { !$0.isEmpty }.compactMap { current in
            guard current.hasPrefix(provider.keyName + "=") else { return current }
            if replaced { return nil }
            replaced = true
            return line
        }
        if !replaced { lines.append(line) }
        do { try writeAtomically(Data((lines.joined(separator: "\n") + "\n").utf8), to: path) }
        catch { showKeyError("Could not save API key: \(error.localizedDescription)") }
    }

    private func showKeyError(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Voxa API Key"
        alert.informativeText = message
        alert.runModal()
    }

    @objc private func testMic() {
        guard !daemonExecutable.isEmpty else { return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: daemonExecutable)
        task.arguments = ["test-mic"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        item.button?.title = "Voxa: testing…"
        task.terminationHandler = { process in
            let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            NSLog("Voxa microphone test: %@", output)
            DispatchQueue.main.async {
                if let peak = output.range(of: "peak ").flatMap({ Int(output[$0.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)) }), peak > 0, process.terminationStatus == 0 {
                    self.item.button?.title = "Voxa: mic OK (peak \(peak))"
                } else { self.item.button?.title = "Voxa: mic silent/error (see log)" }
            }
        }
        do { try task.run() } catch { item.button?.title = "Voxa: test failed"; NSLog("Voxa: %@", String(describing: error)) }
    }

    @objc private func quit() { NSApp.terminate(nil) }
    func applicationWillTerminate(_ notification: Notification) {
        if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: false) }
        daemon?.terminate()
        if client >= 0 { shutdown(client, SHUT_RDWR) }
        osdTimer?.invalidate()
        if osdServer >= 0 { close(osdServer); osdServer = -1; try? FileManager.default.removeItem(at: osdURL) }
        if server >= 0 { close(server); server = -1 }
        if ownsSocket { try? FileManager.default.removeItem(at: socketURL) }
    }
}

private let shortcutCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo else { return Unmanaged.passUnretained(event) }
    return Unmanaged<Voxa>.fromOpaque(userInfo).takeUnretainedValue().shortcut(type, event)
}

#if SHORTCUT_TEST
private let combo = Shortcut(code: 32, modifiers: CGEventFlags.maskCommand.rawValue | CGEventFlags.maskShift.rawValue, label: "⌘⇧U")
assert(combo.matches(32, [.maskCommand, .maskShift, .maskNonCoalesced]))
assert(!combo.matches(32, [.maskCommand]))
assert(!combo.matches(17, [.maskCommand, .maskShift]))
private let decoded = try JSONDecoder().decode(Shortcut.self, from: JSONEncoder().encode(combo))
assert(decoded == combo)
Voxa().testCancelShortcut()
Voxa().testToggleSharingHoldKey()
#elseif VOCABULARY_TEST
private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: directory) }
private let url = directory.appendingPathComponent("config.json")
private func check(_ condition: Bool) { assert(condition) }
private func rejects(_ text: String) {
    do { _ = try VocabularyConfig.parse(text); assertionFailure("Expected invalid vocabulary") }
    catch {}
}
check(try VocabularyConfig.parse("  Jitta  \n\nสวัสดี\nNew York\n") == ["Jitta", "สวัสดี", "New York"])
check(try VocabularyConfig.parse("\u{FEFF}hello\u{00A0}") == ["hello"])
check(try VocabularyConfig.parse("").isEmpty)
check(try VocabularyConfig.parse(String(repeating: "ก", count: 20)).count == 1)
check(try VocabularyConfig.parse((0..<50).map { "word\($0)" }.joined(separator: "\n")).count == 50)
check(try VocabularyConfig.parse("é\ne\u{0301}").count == 2)
rejects("Jitta\nJitta")
rejects(String(repeating: "ก", count: 21))
rejects(String(repeating: "ก้", count: 11))
rejects((0..<51).map { "word\($0)" }.joined(separator: "\n"))
rejects("bad\u{0000}word")
rejects("bad\u{0085}word")
rejects("bad\tword")
try VocabularyConfig(url: url).save("Jitta\nสวัสดี")
check(try VocabularyConfig(url: url).terms == ["Jitta", "สวัสดี"])
private let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
assert((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
try Data("{\"language\":null,\"stopPunctuation\":true,\"keyterms\":[\"old\"]}".utf8).write(to: url)
try VocabularyConfig(url: url).save("new")
private let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
assert(saved["language"] is NSNull && saved["stopPunctuation"] as? Bool == true)
try VocabularyConfig(url: url).save("")
check(try VocabularyConfig(url: url).terms.isEmpty)
private let stale = try VocabularyConfig(url: url)
try VocabularyConfig(url: url).save("external change")
do { try stale.save("overwrite"); assertionFailure("Expected conflict") } catch {}
check(try VocabularyConfig(url: url).terms == ["external change"])
try Data("{bad json".utf8).write(to: url)
do { _ = try VocabularyConfig(url: url); assertionFailure("Expected malformed JSON failure") } catch {}
try Data("{\"keyterms\":null}".utf8).write(to: url)
do { _ = try VocabularyConfig(url: url); assertionFailure("Expected invalid keyterms failure") } catch {}
print("Vocabulary tests passed")
#elseif COMPARISON_UI_TEST
let app = NSApplication.shared
let delegate = Voxa()
app.setActivationPolicy(.accessory)
DispatchQueue.main.async { delegate.showComparison() }
app.run()
#elseif VOCABULARY_UI_TEST
let app = NSApplication.shared
let delegate = Voxa()
app.setActivationPolicy(.accessory)
DispatchQueue.main.async {
    delegate.editVocabulary()
    app.terminate(nil)
}
app.run()
#else
let app = NSApplication.shared
let delegate = Voxa()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
#endif
