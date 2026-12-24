import AppKit
import FridayCore
import SwiftUI

/// Draws whatever state the pill is in. The capsule's size springs between states and
/// clips its content, so everything grows out of the idle mark and collapses back into it.
struct PillView: View {
    @ObservedObject var pill: Pill
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The panel's fixed size: room for the widest message.
    static let canvas = CGSize(width: 440, height: 48)
    /// Gap between the screen's bottom edge and the pill's bottom edge. Everything grows up from here.
    static let bottomOffset: CGFloat = 4

    private static let messageFont = NSFont.systemFont(ofSize: 12, weight: .medium)

    var body: some View {
        let state = pill.state
        ZStack(alignment: .bottom) {
            Color.clear
            capsule(state)
                // Reduce Motion: a new state replaces the whole capsule, so it dissolves instead of resizing.
                .id(reduceMotion ? state : nil)
                .transition(.opacity)
        }
        .padding(.bottom, Self.bottomOffset)
        .animation(Style.fade, value: state)
    }

    private func capsule(_ state: PillState) -> some View {
        let size = Self.size(for: state)
        return ZStack { content(state) }
            .animation(Style.fade, value: state)
            .frame(width: size.width, height: size.height)
            .background(Style.surface)
            .clipShape(Capsule(style: .circular))
            .overlay(Capsule(style: .circular).strokeBorder(Style.hairline, lineWidth: 1))
            .animation(reduceMotion ? Style.fade : state == .idle ? Style.collapse : Style.grow, value: state)
    }

    @ViewBuilder
    private func content(_ state: PillState) -> some View {
        switch state {
        case .idle:
            EmptyView()
        case .listening:
            LevelBars(pill: pill, color: Style.ink).transition(.opacity)
        case .working:
            WorkingDots(color: Style.ink).transition(.opacity)
        case .message(let message):
            Text(message.text)
                .font(Font(Self.messageFont))
                .foregroundStyle(Style.ink)
                .lineLimit(1)
                .fixedSize()
                .id(message)
                .transition(.opacity)
        }
    }

    private static func size(for state: PillState) -> CGSize {
        switch state {
        case .idle:
            CGSize(width: 40, height: 8)
        case .listening, .working:
            CGSize(width: 68, height: 28)
        case .message(let message):
            CGSize(width: ceil((message.text as NSString).size(withAttributes: [.font: messageFont]).width) + 30,
                   height: 30)
        }
    }
}

/// Three dots that breathe in turn: opacity only, so it is the same under Reduce Motion.
private struct WorkingDots: View {
    let color: Color

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            HStack(spacing: 5) {
                ForEach(0 ..< 3, id: \.self) { index in
                    Circle()
                        .fill(color)
                        .frame(width: 5, height: 5)
                        .opacity(0.3 + 0.6 * (0.5 + 0.5 * sin(time * 4.2 - Double(index) * 0.9)))
                }
            }
        }
    }
}
