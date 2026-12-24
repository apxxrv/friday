import SwiftUI

/// The pill's look, shared with the dashboard so both read as one object.
enum Style {
    /// The capsule: dark in light and dark mode alike.
    static let surface = Color(white: 0.05)
    static let ink = Color.white.opacity(0.9)
    static let hairline = Color.white.opacity(0.57)

    static let grow = Animation.spring(duration: 0.35, bounce: 0)
    static let collapse = Animation.spring(duration: 0.28, bounce: 0)
    static let fade = Animation.easeOut(duration: 0.15)

    /// Only for something that needs the user: never decoration.
    static let attention = Color.orange
    static let margin: CGFloat = 44
    /// Room for the navigation capsule that floats over the end of every page.
    static let bottomInset: CGFloat = 96

    /// Rounded, like the pill's own ends.
    static let headline = Font.system(size: 34, weight: .semibold, design: .rounded)
    static let title = Font.system(.title3, design: .rounded, weight: .semibold)
    static let label = Font.system(.body, design: .rounded, weight: .medium)
}
