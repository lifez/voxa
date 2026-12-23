import Foundation
import Security

enum Language: String, Codable, CaseIterable, Identifiable {
    case thai = "th", english = "en"
    var id: Self { self }
    var name: String {
        switch self {
        case .thai: "ไทย"
        case .english: "English"
        }
    }
}

let appGroup = "group.com.lifez.voxa"

/// Written by the app, read by the keyboard at the start of each recording.
struct VoxaSettings: Codable, Equatable {
    var provider = Provider.elevenlabs
    var language = Language.thai
    var secondaryLanguage: Language? = .english
    var removeFillers = true
    var keyterms: [String] = []

    private static let store = UserDefaults(suiteName: appGroup)!

    static func load() -> VoxaSettings {
        guard let data = store.data(forKey: "settings") else { return VoxaSettings() }
        return (try? JSONDecoder().decode(VoxaSettings.self, from: data)) ?? VoxaSettings()
    }

    func save() {
        Self.store.set(try! JSONEncoder().encode(self), forKey: "settings")
    }
}

/// While comparing, consecutive recordings alternate between providers.
enum Comparison {
    static let store = UserDefaults(suiteName: appGroup)!
    static let enabledKey = "compareProviders"
    static let directory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)!

    static var enabled: Bool { store.bool(forKey: enabledKey) }
    static var next: Provider {
        get { store.string(forKey: "compareNext").flatMap(Provider.init) ?? .elevenlabs }
        set { store.set(newValue.rawValue, forKey: "compareNext") }
    }
}

struct VocabularyError: LocalizedError, Equatable {
    let errorDescription: String?
}

/// Same limits as `keyterms_error` in native/config.c.
func parseVocabulary(_ text: String) throws -> [String] {
    let terms = text.components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    guard terms.count <= 50 else { throw VocabularyError(errorDescription: "ใส่ได้ไม่เกิน 50 คำ") }
    var seen = Set<Data>()
    for term in terms {
        guard term.unicodeScalars.count <= 20 else {
            throw VocabularyError(errorDescription: "\"\(term)\" ยาวเกิน 20 ตัวอักษร (นับสระและวรรณยุกต์ด้วย)")
        }
        guard !term.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            throw VocabularyError(errorDescription: "\"\(term)\" มีอักขระที่ใช้ไม่ได้")
        }
        guard seen.insert(Data(term.utf8)).inserted else {
            throw VocabularyError(errorDescription: "\"\(term)\" ซ้ำ")
        }
    }
    return terms
}

/// API keys live in the Keychain, shared with the keyboard through the app group.
enum APIKeyStore {
    private static func query(_ provider: Provider) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword,
         kSecAttrService: "voxa-api-key",
         kSecAttrAccount: provider.rawValue,
         kSecAttrAccessGroup: appGroup]
    }

    static func load(_ provider: Provider) -> String? {
        var item: CFTypeRef?
        let request = query(provider).merging([kSecReturnData: true]) { $1 }
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func save(_ key: String, for provider: Provider) -> OSStatus {
        SecItemDelete(query(provider) as CFDictionary)
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return errSecSuccess }
        let item = query(provider).merging([
            kSecValueData: Data(key.utf8),
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]) { $1 }
        return SecItemAdd(item as CFDictionary, nil)
    }
}
