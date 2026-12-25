import SwiftUI

/// The Go menu: every screen by name, so the keyboard and VoiceOver reach all of them even
/// while a sidebar folder is closed. The six places of daily use take ⌘1 to ⌘6, Search takes
/// ⌘K, and the app menu's Settings… (⌘,) and About show their screens, which live in the one
/// window instead of a second one.
public struct LedgerGoCommands: Commands {
  public init() {}

  public var body: some Commands {
    CommandGroup(replacing: .appInfo) {
      Button("About Ledger Atlas") { Self.show(.about) }
    }
    CommandGroup(replacing: .appSettings) {
      Button("Settings…") { Self.show(.settings) }
        .keyboardShortcut(",", modifiers: .command)
    }
    CommandMenu("Go") {
      let daily = Array(AppDestination.SidebarSection.money.destinations.enumerated())
      ForEach(daily, id: \.element) { place in
        Button(place.element.sidebarTitle) { Self.show(place.element) }
          .keyboardShortcut(KeyEquivalent(Character("\(place.offset + 1)")), modifiers: .command)
      }
      Divider()
      Button(AppDestination.accounts.sidebarTitle) { Self.show(.accounts) }
      Button(AppDestination.search.sidebarTitle) { Self.show(.search) }
        .keyboardShortcut("k", modifiers: .command)
      ForEach(AppDestination.SidebarSection.allCases.filter(\.isFolder), id: \.self) { section in
        Divider()
        ForEach(section.destinations) { destination in
          Button(destination.sidebarTitle) { Self.show(destination) }
        }
      }
    }
  }

  /// Asks the window to show `destination` (`LedgerAtlasRootView.showScreenRequested`).
  @MainActor static func show(_ destination: AppDestination) {
    NotificationCenter.default.post(
      name: LedgerAtlasRootView.showScreenRequested, object: destination.rawValue)
  }
}
