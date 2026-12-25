import Foundation
import Testing

@testable import LedgerAtlasMacUI

@Test func aboutLinksOpenTheMakersOwnPagesOverHTTPS() throws {
  let links = LedgerAbout.contact + LedgerAbout.app
  #expect(Set(links.map(\.id)).count == links.count)
  for link in links {
    let url = try #require(URL(string: link.address), "\(link.id) is not an address")
    #expect(url.scheme == "https", "\(link.id) is not https")
    let path = url.pathComponents.dropFirst()
    switch url.host() {
    case "github.com": #expect(path.first == "praxstack", "\(link.id) opens someone else's GitHub page")
    case "x.com": #expect(path.first == "0xPraxLannister", "\(link.id) opens someone else's X page")
    case "www.linkedin.com":
      #expect(Array(path.prefix(2)) == ["in", "prakharshekhar"], "\(link.id) opens someone else's profile")
    case "prax-portfolio-one.vercel.app": break
    default: Issue.record("\(link.id) opens an unexpected site: \(link.address)")
    }
    #expect(LedgerTheme.palette.indices.contains(link.colour))
  }
}

@Test func aboutShowsTheAppsVersionAndNeverItsHosts() {
  let info: [String: Any] = ["CFBundleShortVersionString": "1.0.0", "CFBundleVersion": "7"]
  #expect(
    LedgerAbout.versionLine(bundleIdentifier: "com.praxstack.ledgeratlas", info: info)
      == "Version 1.0.0 (build 7)")
  #expect(
    LedgerAbout.versionLine(
      bundleIdentifier: "com.praxstack.ledgeratlas", info: ["CFBundleShortVersionString": "1.0.0"])
      == "Version 1.0.0")
  #expect(LedgerAbout.versionLine(bundleIdentifier: "com.apple.dt.xctest.tool", info: info) == "Development build")
  #expect(LedgerAbout.versionLine(bundleIdentifier: nil, info: [:]) == "Development build")
}

/// The credit opens About from the sidebar, and the app menu's About shows the same screen.
@Test func aboutIsReachableFromTheSidebarAndTheAppMenu() throws {
  #expect(AppDestination.pinnedInSidebar.contains(.about))
  let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().appendingPathComponent("Sources/LedgerAtlasMacUI")
  let menu = try String(contentsOf: sources.appendingPathComponent("LedgerGoCommands.swift"), encoding: .utf8)
  #expect(menu.contains("CommandGroup(replacing: .appInfo)"))
}
