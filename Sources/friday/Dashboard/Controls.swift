import SwiftUI

/// A small version of the pill, for the one thing to press.
struct PillButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Style.label)
            .foregroundStyle(Style.ink)
            .padding(.horizontal, 16)
            .frame(height: 32)
            .background(Style.surface, in: Capsule(style: .circular))
            .overlay(Capsule(style: .circular).strokeBorder(Style.hairline.opacity(0.35), lineWidth: 1))
            .opacity(enabled ? configuration.isPressed ? 0.75 : 1 : 0.35)
            .contentShape(Capsule())
    }
}

/// A field with the pill's ends.
struct PillField: TextFieldStyle {
    func _body(configuration: TextField<_Label>) -> some View {
        configuration
            .textFieldStyle(.plain)
            .padding(.horizontal, 14)
            .frame(height: 32)
            .background(.primary.opacity(0.06), in: Capsule(style: .circular))
    }
}
