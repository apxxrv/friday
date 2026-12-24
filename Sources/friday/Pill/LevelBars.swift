import SwiftUI

/// The mic level as a row of bars, tallest in the middle. One Canvas redrawn at 30 Hz;
/// it exists only while listening.
struct LevelBars: View {
    let pill: Pill
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let reach: [Double] = [0.35, 0.55, 0.8, 0.95, 1, 0.9, 0.75, 0.5, 0.3]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { timeline in
            let level = pill.level
            let time = timeline.date.timeIntervalSinceReferenceDate
            let still = reduceMotion
            Canvas { context, size in
                let width = 3.0, gap = 3.0, rest = 3.0
                let total = Double(Self.reach.count) * (width + gap) - gap
                for (index, reach) in Self.reach.enumerated() {
                    // Each bar sways on its own beat so the row never moves as one block.
                    let sway = still ? 1 : 0.72 + 0.28 * sin(time * 11 + Double(index) * 1.9)
                    let height = rest + (size.height - rest) * level * reach * sway
                    let bar = CGRect(x: (size.width - total) / 2 + Double(index) * (width + gap),
                                     y: (size.height - height) / 2, width: width, height: height)
                    context.fill(Path(roundedRect: bar, cornerRadius: width / 2), with: .color(color))
                }
            }
        }
        .frame(width: 52, height: 16)
    }
}

/// The same row at rest: no timer, nothing moving.
struct RestingBars: View {
    let color: Color

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0 ..< 9, id: \.self) { _ in Circle().fill(color).frame(width: 3, height: 3) }
        }
        .frame(width: 52, height: 16)
    }
}
