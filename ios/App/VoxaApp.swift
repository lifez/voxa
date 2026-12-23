import AVFAudio
import SwiftUI

@main
struct VoxaApp: App {
    var body: some Scene {
        WindowGroup { SettingsView() }
    }
}

struct SettingsView: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var settings = VoxaSettings.load()
    @AppStorage(Comparison.enabledKey, store: Comparison.store) private var comparing = false
    @StateObject private var comparison = ComparisonModel(directory: Comparison.directory)
    @State private var microphone = AVAudioApplication.shared.recordPermission

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button(action: requestMicrophone) {
                        LabeledContent("ไมโครโฟน", value: microphone == .granted ? "อนุญาตแล้ว" : "อนุญาต")
                    }
                    .disabled(microphone == .granted)
                    Button(action: openSettings) {
                        LabeledContent("เพิ่มคีย์บอร์ดและ Full Access", value: "ตั้งค่า")
                    }
                }
                Section {
                    Toggle("เปรียบเทียบสองเจ้า", isOn: $comparing)
                    if !comparing {
                        Picker("ผู้ให้บริการ", selection: $settings.provider) {
                            ForEach(Provider.allCases) { Text($0.name).tag($0) }
                        }
                    }
                    NavigationLink {
                        ComparisonView(model: comparison)
                            .navigationTitle("ผลเปรียบเทียบ")
                            .scrollDismissesKeyboard(.interactively)
                    } label: {
                        LabeledContent("ผลเปรียบเทียบ", value: comparison.pending.isEmpty ? "" : "รอตรวจ \(comparison.pending.count)")
                    }
                }
                Section {
                    ForEach(comparing ? Provider.allCases : [settings.provider]) { APIKeyField(provider: $0) }
                }
                Section {
                    Picker("ภาษาหลัก", selection: $settings.language) {
                        ForEach(Language.allCases) { Text($0.name).tag($0) }
                    }
                    Picker("ภาษารอง", selection: $settings.secondaryLanguage) {
                        ForEach(Language.allCases.filter { $0 != settings.language }) { Text($0.name).tag(Optional($0)) }
                        Text("ไม่มี").tag(Language?.none)
                    }
                    Toggle("ตัดคำเอ่อ อ่า", isOn: $settings.removeFillers)
                    NavigationLink {
                        VocabularyView(terms: $settings.keyterms)
                    } label: {
                        LabeledContent("คำศัพท์เฉพาะ", value: "\(settings.keyterms.count)")
                    }
                }
            }
            .foregroundStyle(.primary)
            .navigationTitle("Voxa")
        }
        .onChange(of: settings.language) { old, language in
            if settings.secondaryLanguage == language { settings.secondaryLanguage = old }
        }
        .onChange(of: settings) { _, settings in settings.save() }
        .onChange(of: scenePhase) {
            microphone = AVAudioApplication.shared.recordPermission
            comparison.reload()
        }
    }

    private func requestMicrophone() {
        // iOS shows the prompt once; after a refusal only Settings can change it.
        guard microphone == .undetermined else { return openSettings() }
        Task {
            _ = await AVAudioApplication.requestRecordPermission()
            microphone = AVAudioApplication.shared.recordPermission
        }
    }

    private func openSettings() {
        openURL(URL(string: UIApplication.openSettingsURLString)!)
    }
}

private struct APIKeyField: View {
    let provider: Provider
    @State private var key = ""
    @State private var failed = false

    var body: some View {
        LabeledContent("\(provider.name) API key") {
            SecureField("ใส่ key", text: $key)
                .multilineTextAlignment(.trailing)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier("apiKey-\(provider.rawValue)")
        }
        .onAppear { key = APIKeyStore.load(provider) ?? "" }
        .onChange(of: key) { failed = APIKeyStore.save(key, for: provider) != errSecSuccess }
        .alert("บันทึก API key ไม่ได้", isPresented: $failed) {}
    }
}

struct VocabularyView: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var terms: [String]
    @State private var text = ""
    @State private var error: VocabularyError?

    var body: some View {
        TextEditor(text: $text)
            .padding(.horizontal)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .navigationTitle("หนึ่งคำต่อบรรทัด")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("บันทึก", action: save) }
            .onAppear { text = terms.joined(separator: "\n") }
            .alert(error?.errorDescription ?? "", isPresented: .constant(error != nil)) {
                Button("แก้ไข") { error = nil }
            }
    }

    private func save() {
        do {
            terms = try parseVocabulary(text)
            dismiss()
        } catch { self.error = error as? VocabularyError }
    }
}
