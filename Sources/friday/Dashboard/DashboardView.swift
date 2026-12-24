import SwiftUI

enum Page: String, CaseIterable, Identifiable {
    case home = "Home", words = "Words", settings = "Settings"
    var id: Self { self }

    var shortcut: KeyEquivalent {
        switch self {
        case .home: "1"
        case .words: "2"
        case .settings: "3"
        }
    }
}

/// A quiet page with the pill at the bottom, opened up into the navigation.
struct DashboardView: View {
    @ObservedObject var model: DashboardModel
    @ObservedObject var pill: Pill
    @State var page = Page.home

    var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView {
                Group {
                    switch page {
                    case .home: HomePage(model: model, state: pill.state)
                    case .words: WordsPage(model: model)
                    case .settings: SettingsPage(model: model)
                    }
                }
                .frame(maxWidth: 620, alignment: .leading)
                .padding(.horizontal, Style.margin)
                .padding(.top, 64)
                .padding(.bottom, Style.bottomInset)
                .frame(maxWidth: .infinity)
            }
            .id(page)
            .transition(.opacity)
            Navigation(page: $page, pill: pill).padding(.bottom, 20)
        }
        .animation(Style.fade, value: page)
        .background(Color(nsColor: .textBackgroundColor))
        .ignoresSafeArea()
    }
}

/// The pill, grown to hold three words. Its bars rest while idle and move with the user's voice.
private struct Navigation: View {
    @Binding var page: Page
    @ObservedObject var pill: Pill
    @Namespace private var selection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 2) {
            ZStack {
                if pill.state == .listening {
                    LevelBars(pill: pill, color: Style.ink)
                } else {
                    RestingBars(color: Style.ink.opacity(0.45))
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 8)
            .accessibilityHidden(true)
            ForEach(Page.allCases) { item in
                Button { page = item } label: {
                    Text(item.rawValue)
                        .font(.system(.body, design: .rounded, weight: .medium))
                        .foregroundStyle(item == page ? Style.surface : Style.ink)
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background {
                            if item == page {
                                Capsule(style: .circular).fill(Style.ink).matchedGeometryEffect(id: "page", in: selection)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(item.shortcut)
                .accessibilityAddTraits(item == page ? .isSelected : [])
            }
        }
        .padding(5)
        .background(Style.surface, in: Capsule(style: .circular))
        .overlay(Capsule(style: .circular).strokeBorder(Style.hairline.opacity(0.35), lineWidth: 1))
        .shadow(color: .black.opacity(0.18), radius: 14, y: 5)
        .animation(reduceMotion ? nil : Style.collapse, value: page)
    }
}
