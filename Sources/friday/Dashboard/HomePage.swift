import FridayCore
import SwiftUI

/// What Friday is doing, how to use it, and the latest dictations.
struct HomePage: View {
    @ObservedObject var model: DashboardModel
    let state: PillState

    var body: some View {
        VStack(alignment: .leading, spacing: 36) {
            VStack(alignment: .leading, spacing: 12) {
                Text(headline).font(Style.headline).fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity).animation(Style.fade, value: headline)
                    .accessibilityAddTraits(.isHeader)
                Text(model.isReady
                    ? "Click where you want the text, then talk. To fix writing you already have, select it and double\u{2011}tap Fn."
                    : "Friday starts working as soon as these are done.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !model.isReady || !model.setup.fnKeyFree { SetupList(model: model) }
            if model.isReady || !model.days.isEmpty { history }
        }
    }

    private var headline: String {
        guard model.isReady else { return "Let's get Friday\nready to listen." }
        return switch state {
        case .listening: "Listening.\nLet go when you're done."
        case .working: "Got it.\nWriting it down."
        case .idle, .message: "Ready.\nHold Fn to dictate."
        }
    }

    @ViewBuilder private var history: some View {
        if model.days.isEmpty {
            Text("Your dictations will be listed here, so you can copy one again. They stay on this Mac.")
                .foregroundStyle(.secondary)
        }
        LazyVStack(alignment: .leading, spacing: 28) {
            ForEach(model.days) { day in
                VStack(alignment: .leading, spacing: 4) {
                    Text(Self.name(of: day.id)).font(Style.title).accessibilityAddTraits(.isHeader)
                    ForEach(Array(day.entries.enumerated()), id: \.offset) { _, entry in
                        DictationRow(entry: entry) { model.copy(entry.text) }
                    }
                }
            }
        }
    }

    private static func name(of day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.wide).day().month(.wide))
    }
}

/// One dictation. The whole row copies it.
private struct DictationRow: View {
    let entry: HistoryEntry
    let copy: () -> Void
    @State private var hovering = false
    @State private var copied = false

    var body: some View {
        Button {
            copy()
            copied = true
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text(entry.date, format: .dateTime.hour().minute())
                    .monospacedDigit().foregroundStyle(.secondary)
                    .frame(width: 68, alignment: .leading)
                Text(entry.text).lineLimit(4).multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(copied ? "Copied" : "Copy").font(Style.label).foregroundStyle(.secondary)
                    // One width for both words, so copying never rewraps the text.
                    .frame(width: 54, alignment: .trailing)
                    .opacity(hovering || copied ? 1 : 0)
            }
            .padding(.vertical, 9)
            .padding(.horizontal, 12)
            .background(.primary.opacity(hovering ? 0.05 : 0), in: RoundedRectangle(cornerRadius: 12))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The text lines up with the headline; only the highlight reaches past it.
        .padding(.horizontal, -12)
        .onHover { hovering = $0 }
        .task(id: copied) {
            guard copied, (try? await Task.sleep(for: .seconds(1.5))) != nil else { return }
            copied = false
        }
        .accessibilityHint("Copies this dictation")
    }
}
