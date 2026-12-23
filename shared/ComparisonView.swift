import SwiftUI

final class ComparisonModel: ObservableObject {
    @Published private(set) var dictations: [Dictation] = []
    @Published private(set) var reviews: [String: Review] = [:]
    @Published var error: String?
    private let files: ComparisonFiles

    init(directory: URL) {
        files = ComparisonFiles(directory: directory)
        reload()
    }

    var pending: [Dictation] { dictations.filter { reviews[$0.id] == nil }.reversed() }
    var reviewed: [Dictation] { dictations.filter { reviews[$0.id] != nil }.reversed() }

    func reload() {
        dictations = files.dictations()
        reviews = files.reviews()
    }

    func review(_ dictation: Dictation, corrected: String) {
        var updated = reviews
        updated[dictation.id] = Review(transcript: dictation.text, corrected: corrected)
        attempt { try files.save(updated) }
    }

    func clear() { attempt { try files.clear() } }

    private func attempt(_ action: () throws -> Void) {
        do { try action() } catch { self.error = error.localizedDescription }
        reload()
    }
}

struct ComparisonView: View {
    @ObservedObject var model: ComparisonModel
    @State private var editing: String?
    @State private var correction = ""
    @State private var confirmingClear = false

    var body: some View {
        Form {
            Section { summary }
            if !model.pending.isEmpty {
                Section("รอตรวจ \(model.pending.count)") {
                    ForEach(model.pending) { pendingRow($0) }
                }
            }
            if !model.reviewed.isEmpty {
                Section("ตรวจแล้ว") {
                    ForEach(model.reviewed) { reviewedRow($0) }
                }
            }
            if !model.dictations.isEmpty {
                Section {
                    Button("ล้างข้อมูล", role: .destructive) { confirmingClear = true }
                        .confirmationDialog("ล้างข้อมูลเปรียบเทียบทั้งหมด?", isPresented: $confirmingClear, titleVisibility: .visible) {
                            Button("ล้างข้อมูล", role: .destructive) { model.clear() }
                        }
                }
            }
        }
        .formStyle(.grouped)
        .alert(model.error ?? "", isPresented: .constant(model.error != nil)) {
            Button("ตกลง") { model.error = nil }
        }
    }

    private var summary: some View {
        let sides = Provider.allCases.map { ProviderSummary($0, dictations: model.dictations, reviews: model.reviews) }
        return Grid(alignment: .trailing, horizontalSpacing: 16, verticalSpacing: 12) {
            GridRow {
                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                ForEach(Provider.allCases) { Text($0.name).bold() }
            }
            row("ความถูกต้อง", sides.map(\.accuracy), higherWins: true) { $0.formatted(.percent.precision(.fractionLength(1))) }
            row("รอข้อความหลังหยุดพูด", sides.map(\.wait), higherWins: false, format: seconds)
            row("เชื่อมต่อ", sides.map(\.ready), higherWins: false, format: seconds)
            GridRow {
                label("ตรวจแล้ว")
                ForEach(Array(sides.enumerated()), id: \.offset) { Text("\($1.reviewed)/\($1.count)") }
            }
        }
        .monospacedDigit()
    }

    private func seconds(_ value: Double) -> String { String(format: "%.2f วิ", value) }

    private func label(_ text: String) -> some View {
        Text(text).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading).gridColumnAlignment(.leading)
    }

    private func row(_ title: String, _ values: [Double?], higherWins: Bool, format: @escaping (Double) -> String) -> some View {
        let known = values.compactMap { $0 }
        let best = known.count == values.count && Set(known).count > 1 ? (higherWins ? known.max() : known.min()) : nil
        return GridRow {
            label(title)
            ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                Text(value.map(format) ?? "-").fontWeight(value != nil && value == best ? .bold : .regular)
            }
        }
    }

    // The provider stays hidden until the review is saved, so it cannot sway the judgement.
    private func pendingRow(_ dictation: Dictation) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if editing == dictation.id {
                TextField("", text: $correction, axis: .vertical)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("correction")
                HStack {
                    Button("บันทึก") {
                        model.review(dictation, corrected: correction.trimmingCharacters(in: .whitespacesAndNewlines))
                        editing = nil
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(correction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("ยกเลิก") { editing = nil }.buttonStyle(.bordered)
                }
            } else {
                Text(dictation.text).textSelection(.enabled)
                HStack {
                    Button("ถูกหมด") { model.review(dictation, corrected: dictation.text) }
                    Button("แก้คำผิด") {
                        correction = dictation.text
                        editing = dictation.id
                    }
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func reviewedRow(_ dictation: Dictation) -> some View {
        HStack(alignment: .top) {
            Text(model.reviews[dictation.id]?.text ?? "")
            Spacer()
            VStack(alignment: .trailing) {
                Text(dictation.provider.name)
                Text((model.reviews[dictation.id]?.accuracy ?? 0).formatted(.percent.precision(.fractionLength(1)))).monospacedDigit()
            }
            .foregroundStyle(.secondary)
        }
    }
}
