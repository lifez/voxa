import OSLog
import UIKit

private let log = Logger(subsystem: "com.lifez.voxa.keyboard", category: "dictation")

final class KeyboardViewController: UIInputViewController {
    private enum Layer { case letters, numbers, symbols }
    private typealias Key = (view: UIView, width: CGFloat)
    private enum Shift { case off, once, locked }

    /// Gemini closes transcription sessions at 10 minutes; leave time for the last words.
    private static let recordingLimit = 570 * TranscriptionSession.bytesPerSecond

    private let capture = WebAudioCapture()
    private let bar = DictationBar()
    private let rows = UIStackView()
    private var session: TranscriptionSession?
    private var recordedBytes = 0
    private var stopped = Date()
    private var comparedProvider: Provider?
    private var layer = Layer.letters
    private var shift = Shift.off
    private var lastShiftTap = Date.distantPast
    private var deleteRepeat: Timer?

    override func viewDidLoad() {
        super.viewDidLoad()
        rows.axis = .vertical
        rows.distribution = .fillEqually
        for subview in [bar, rows] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        let bottom = rows.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -3)
        bottom.priority = .init(999) // The system sizes the view to zero while the keyboard animates in.
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: view.topAnchor, constant: 4),
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: 54),
            rows.topAnchor.constraint(equalTo: bar.bottomAnchor),
            rows.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 3),
            rows.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -3),
            rows.heightAnchor.constraint(equalToConstant: 216),
            bottom,
        ])
        bar.onStart = { [weak self] in self?.startDictation() }
        bar.onCancel = { [weak self] in self?.endDictation() }
        bar.onFinish = { [weak self] in self?.finishDictation() }
        capture.onAudio = { [weak self] data, level in self?.record(data, level: level) }
        capture.onFailed = { [weak self] reason in
            log.error("microphone: \(reason, privacy: .public)")
            // recordPermission stays stale in a keyboard that was running when the app got permission,
            // so only a refused recording tells the truth.
            let refused = reason.contains("NotAllowedError")
            self?.endDictation(message: refused ? "เปิดแอป Voxa แล้วอนุญาตไมค์ก่อน" : "เปิดไมค์ไม่ได้ ลองใหม่")
        }
        capture.attach(to: view)
        buildKeys()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        buildKeys() // needsInputModeSwitchKey is only known once the keyboard is on screen.
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopDeleting()
        endDictation()
    }

    // MARK: - Dictation

    private func startDictation() {
        guard hasFullAccess else { return bar.state = .idle(message: "เปิด Full Access ในตั้งค่าก่อน") }
        var settings = VoxaSettings.load()
        let comparing = Comparison.enabled
        if comparing { settings.provider = Comparison.next }
        guard let key = APIKeyStore.load(settings.provider) else {
            return bar.state = .idle(message: "ใส่ \(settings.provider.name) API key ในแอป Voxa ก่อน")
        }
        var endpoint: URL?
        #if DEBUG
        endpoint = UserDefaults(suiteName: appGroup)?.string(forKey: "testEndpoint").flatMap(URL.init)
        #endif
        recordedBytes = 0
        let session = TranscriptionSession(settings: settings, apiKey: key, endpoint: endpoint) { [weak self] text, error in
            self?.transcribed(text, error: error)
        }
        self.session = session
        comparedProvider = comparing ? settings.provider : nil
        if comparing { Comparison.next = settings.provider.next }
        bar.state = .recording
        session.start()
        capture.start()
    }

    private func record(_ data: Data, level: Float) {
        guard let session else { return }
        recordedBytes += data.count
        session.append(data)
        bar.add(level: level)
        if recordedBytes >= Self.recordingLimit, bar.state == .recording { finishDictation() }
    }

    private func finishDictation() {
        guard let session else { return }
        bar.state = .transcribing
        stopped = Date()
        capture.stop { session.finish() }
    }

    private func transcribed(_ text: String, error: Error?) {
        if !text.isEmpty { textDocumentProxy.insertText(text) }
        guard let error else {
            saveComparison(text)
            return endDictation()
        }
        log.error("transcription: \(String(describing: error), privacy: .public)")
        endDictation(message: text.isEmpty ? error.localizedDescription : "ได้ข้อความแค่บางส่วน: \(error.localizedDescription)")
    }

    private func saveComparison(_ text: String) {
        guard let comparedProvider, let session, !text.isEmpty else { return }
        let dictation = Dictation(
            id: UUID().uuidString, date: Date().timeIntervalSince1970, provider: comparedProvider, text: text,
            ready: session.readyAfter, wait: Date().timeIntervalSince(stopped),
            audio: Double(recordedBytes) / Double(TranscriptionSession.bytesPerSecond))
        do { try ComparisonFiles(directory: Comparison.directory).append(dictation) }
        catch { log.error("comparison: \(error.localizedDescription, privacy: .public)") }
    }

    private func endDictation(message: String? = nil) {
        capture.cancel()
        session?.cancel()
        session = nil
        bar.state = .idle(message: message)
    }

    // MARK: - Keys

    private func buildKeys() {
        rows.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let characters: [String]
        switch layer {
        case .letters: characters = ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
        case .numbers: characters = ["1234567890", "-/:;()฿&@\"", ".,?!'"]
        case .symbols: characters = ["[]{}#%^*+=", "_\\|~<>€£$•", ".,?!'"]
        }
        rows.addArrangedSubview(row(characterKeys(characters[0], width: 1)))
        // Nine letters keep the same key width as the ten above them.
        rows.addArrangedSubview(row(characterKeys(characters[1], width: 1), units: 10))
        let thirdRow = characterKeys(characters[2], width: layer == .letters ? 1 : 1.4)
        rows.addArrangedSubview(row([(modifierKey(), 1.5)] + thirdRow + [(deleteKey(), 1.5)]))
        rows.addArrangedSubview(row(bottomKeys()))
    }

    private func row(_ keys: [Key], units: CGFloat? = nil) -> UIView {
        let container = UIView()
        let total = units ?? keys.reduce(0) { $0 + $1.width }
        let stack = UIStackView(arrangedSubviews: keys.map(\.view))
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
        ] + keys.map { $0.view.widthAnchor.constraint(equalTo: container.widthAnchor, multiplier: $0.width / total) })
        return container
    }

    private func characterKeys(_ characters: String, width: CGFloat) -> [Key] {
        characters.map { character in
            let text = shift == .off ? String(character) : character.uppercased()
            let key = KeyButton(title: text, label: text)
            key.addAction(UIAction { [weak self] _ in self?.type(text) }, for: .touchDown)
            return (key, width)
        }
    }

    private func type(_ text: String) {
        textDocumentProxy.insertText(text)
        guard shift == .once else { return }
        shift = .off
        buildKeys()
    }

    private func modifierKey() -> UIView {
        switch layer {
        case .letters:
            let symbol = switch shift {
            case .off: "shift"
            case .once: "shift.fill"
            case .locked: "capslock.fill"
            }
            let key = KeyButton(symbol: symbol, label: "shift")
            key.addAction(UIAction { [weak self] _ in self?.tapShift() }, for: .touchDown)
            return key
        case .numbers: return layerKey("#+=", .symbols)
        case .symbols: return layerKey("123", .numbers)
        }
    }

    private func tapShift() {
        let doubleTap = Date().timeIntervalSince(lastShiftTap) < 0.3
        lastShiftTap = Date()
        shift = doubleTap ? .locked : shift == .off ? .once : .off
        buildKeys()
    }

    private func layerKey(_ title: String, _ target: Layer) -> UIView {
        let key = KeyButton(title: title, label: title, fontSize: 16)
        key.addAction(UIAction { [weak self] _ in
            self?.layer = target
            self?.shift = .off
            self?.buildKeys()
        }, for: .touchUpInside)
        return key
    }

    private func deleteKey() -> UIView {
        let key = KeyButton(symbol: "delete.left", label: "delete")
        key.addAction(UIAction { [weak self] _ in self?.startDeleting() }, for: .touchDown)
        key.addAction(UIAction { [weak self] _ in self?.stopDeleting() }, for: [.touchUpInside, .touchUpOutside, .touchCancel])
        return key
    }

    private func startDeleting() {
        textDocumentProxy.deleteBackward()
        let timer = Timer(fire: Date().addingTimeInterval(0.45), interval: 0.08, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.textDocumentProxy.deleteBackward() }
        }
        RunLoop.main.add(timer, forMode: .common)
        deleteRepeat = timer
    }

    private func stopDeleting() {
        deleteRepeat?.invalidate()
        deleteRepeat = nil
    }

    private func bottomKeys() -> [Key] {
        let space = KeyButton(title: "Voxa", label: "space", fontSize: 16)
        space.addAction(UIAction { [weak self] _ in self?.type(" ") }, for: .touchDown)
        let enter = KeyButton(symbol: "return", label: "return")
        enter.addAction(UIAction { [weak self] _ in self?.type("\n") }, for: .touchUpInside)
        var keys: [Key] = [(layer == .letters ? layerKey("123", .numbers) : layerKey("ABC", .letters), 2.5)]
        // On Face ID iPhones the system draws its own globe below the keyboard.
        if needsInputModeSwitchKey {
            let globe = KeyButton(symbol: "globe", label: "คีย์บอร์ดถัดไป")
            globe.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
            keys.append((globe, 1.2))
        }
        return keys + [(space, 5), (enter, 2.5)]
    }
}
