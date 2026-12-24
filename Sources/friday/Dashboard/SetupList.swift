import SwiftUI

/// The steps between a fresh install and the first dictation. Finished ones stay, checked off.
struct SetupList: View {
    @ObservedObject var model: DashboardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            SetupStep(
                done: model.setup.microphone, title: "Let Friday hear you",
                detail: "Your voice is turned into text on this Mac. The audio never leaves it.",
                action: "Open microphone settings") { SystemSetup.open(.microphone) }
            SetupStep(
                done: model.setup.accessibility, title: "Let Friday type for you",
                detail: "Turn on Friday under Accessibility, so it can put text where your cursor is.",
                action: "Open accessibility settings") { SystemSetup.open(.accessibility) }
            SetupStep(
                done: model.setup.fnKeyFree, title: "Free up the Fn key",
                detail: "In Keyboard settings, set “Press 🌐 key to” to “Do Nothing”.",
                action: "Open keyboard settings") { SystemSetup.open(.keyboard) }
            SetupStep(done: model.speechModel == .ready, title: "Get the speech model", detail: modelDetail)
        }
    }

    private var modelDetail: String {
        switch model.speechModel {
        case .ready: "On this Mac and ready."
        case .loading(let fraction?): "Downloading once, about 460 MB. \(fraction.formatted(.percent.precision(.fractionLength(0)))) done."
        case .loading(nil): "Getting it ready."
        case .failed: "The download didn't finish. Check your connection; Friday keeps trying."
        }
    }
}

private struct SetupStep: View {
    let done: Bool
    let title: String
    let detail: String
    var action: String?
    var perform: () -> Void = {}

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(done ? AnyShapeStyle(.secondary) : AnyShapeStyle(Style.attention))
                .accessibilityLabel(done ? "Done" : "To do")
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(Style.title)
                if !done {
                    Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let action { Button(action, action: perform).buttonStyle(PillButton()).padding(.top, 6) }
                }
            }
        }
        .accessibilityElement(children: .contain)
    }
}
