import SwiftUI

/// Names and terms Friday should spell the user's way.
struct WordsPage: View {
    @ObservedObject var model: DashboardModel
    @State private var term = ""
    @State private var heard = ""
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 32) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Words you use.").font(Style.headline).accessibilityAddTraits(.isHeader)
                Text("Add names and terms Friday gets wrong. When you correct a word after dictating, Friday adds it here by itself.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                TextField("Word", text: $term, prompt: Text("Word, like Supabase"))
                    .focused($typing)
                TextField("Heard as", text: $heard, prompt: Text("Heard as (optional)"))
                Button("Add word", action: add).buttonStyle(PillButton()).disabled(cleaned(term).isEmpty)
            }
            .textFieldStyle(PillField())
            .onSubmit(add)
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(model.words) { word in
                    WordRow(word: word) { model.remove(word) }
                }
            }
        }
    }

    private func add() {
        guard !cleaned(term).isEmpty else { return }
        model.add(cleaned(term), heardAs: cleaned(heard))
        term = ""
        heard = ""
        typing = true
    }

    private func cleaned(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}

private struct WordRow: View {
    let word: Word
    let remove: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(word.term).font(Style.label)
            if let heard = word.heard { Text("heard as “\(heard)”").foregroundStyle(.secondary) }
            Spacer()
            Button("Remove \(word.term)", systemImage: "xmark", action: remove)
                .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                .opacity(hovering ? 1 : 0.35)
                .help("Remove")
        }
        .padding(.vertical, 9)
        .padding(.horizontal, 12)
        .background(.primary.opacity(hovering ? 0.05 : 0), in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, -12)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}
