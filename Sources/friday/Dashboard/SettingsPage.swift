import SwiftUI

struct SettingsPage: View {
    @ObservedObject var model: DashboardModel
    @AppStorage(OutputMute.defaultsKey) private var mutes = true
    @State private var key = ""
    @State private var confirmingDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: 36) {
            Text("Settings").font(Style.headline).accessibilityAddTraits(.isHeader)
            section("Cleanup", """
            Tidies what you say and powers the double\u{2011}tap fix, using your own Groq key.

            With a key, Friday sends Groq the text you dictate or select, your word list, and the app name, nearby \
            text and names on screen. Now and then it sends recent dictations, to learn words it keeps mishearing. \
            Your voice is never sent. Without a key, no text leaves this Mac.
            """) { cleanup }
            section("Sound", nil) {
                Toggle("Mute other sound while I talk", isOn: $mutes).toggleStyle(.switch)
            }
            section("History", "Your dictations are kept in a file only your account can read.") {
                Button("Delete all dictations") { confirmingDelete = true }
                    .buttonStyle(PillButton()).disabled(model.days.isEmpty)
                    .confirmationDialog("Delete all dictations?", isPresented: $confirmingDelete) {
                        Button("Delete all dictations", role: .destructive) { model.deleteHistory() }
                    } message: {
                        Text("This removes them from this Mac. It can't be undone.")
                    }
            }
        }
    }

    private func section(_ title: String, _ detail: String?, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(Style.title).accessibilityAddTraits(.isHeader)
            if let detail { Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            content().padding(.top, 4)
        }
    }

    @ViewBuilder private var cleanup: some View {
        if model.hasKey {
            HStack(spacing: 14) {
                Text("Cleanup is on.").font(Style.label)
                Button("Remove key") { Task { await model.removeKey() } }.buttonStyle(PillButton())
            }
        } else {
            HStack(spacing: 10) {
                SecureField("Groq API key", text: $key, prompt: Text("Groq API key")).textFieldStyle(PillField()).onSubmit(save)
                Button("Save key", action: save).buttonStyle(PillButton())
                    .disabled(trimmed.isEmpty || model.keyCheck == .checking)
            }
            if let message = model.keyCheck.message { Text(message).foregroundStyle(.secondary) }
            Link("Get a free key from Groq", destination: URL(string: "https://console.groq.com/keys")!).font(Style.label)
        }
    }

    private var trimmed: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func save() {
        guard !trimmed.isEmpty else { return }
        Task { if await model.save(key: trimmed) { key = "" } }
    }
}
