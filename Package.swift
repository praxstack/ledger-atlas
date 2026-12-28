// swift-tools-version: 6.2

import PackageDescription

let package = Package(
  name: "LedgerAtlas",
  platforms: [.macOS(.v15)],
  products: [
    .library(name: "LedgerCore", targets: ["LedgerCore"]),
    .library(name: "MMImport", targets: ["MMImport"]),
    .library(name: "MMFixtures", targets: ["MMFixtures"]),
    .library(name: "LedgerAtlasMacUI", targets: ["LedgerAtlasMacUI"]),
    .library(name: "LedgerWeb", targets: ["LedgerWeb"]),
    .executable(name: "mmctl", targets: ["mmctl"]),
    .executable(name: "LedgerAtlasMac", targets: ["LedgerAtlasMac"]),
  ],
  targets: [
    .target(
      name: "CSQLite",
      publicHeadersPath: "include",
      linkerSettings: [.linkedLibrary("sqlite3"), .linkedLibrary("z")]
    ),
    .target(name: "LedgerCore"),
    .target(name: "LedgerAdapterSemantics", dependencies: ["LedgerCore"]),
    .target(
      name: "LedgerStore",
      dependencies: ["CSQLite", "LedgerCore", "LedgerAdapterSemantics"],
      linkerSettings: [.linkedFramework("Security")]),
    .target(
      name: "MMImport",
      dependencies: ["CSQLite", "LedgerCore", "LedgerStore", "LedgerAdapterSemantics"]),
    .target(name: "MMFixtures", dependencies: ["LedgerCore"]),
    // The phone and iPad view's pages and HTTP rules. Foundation only, no networking.
    .target(name: "LedgerWeb"),
    .target(
      name: "LedgerAtlasMacUI", dependencies: ["MMImport", "LedgerStore", "CSQLite", "LedgerWeb"],
      linkerSettings: [
        .linkedFramework("ImageIO"), .linkedFramework("LocalAuthentication"),
        .linkedFramework("Network"),
        .linkedFramework("UserNotifications"),
        .linkedFramework("Vision"),
      ]),
    .executableTarget(name: "mmctl", dependencies: ["LedgerCore", "MMImport"]),
    .executableTarget(
      name: "LedgerAtlasMac", dependencies: ["LedgerAtlasMacUI"],
      linkerSettings: [.linkedFramework("AppIntents")]),
    .testTarget(
      name: "LedgerCoreTests", dependencies: ["LedgerCore", "MMImport", "MMFixtures"],
      // The CSV golden file is read from disk by path.
      exclude: ["Exchange/Fixtures"]),
    .testTarget(
      name: "LedgerStoreTests",
      dependencies: ["CSQLite", "LedgerCore", "LedgerStore", "LedgerAdapterSemantics"]),
    .testTarget(
      name: "MMImportTests", dependencies: ["CSQLite", "LedgerCore", "LedgerStore", "MMImport"],
      // Read from disk by path, not bundled.
      exclude: ["Fixtures"]),
    .testTarget(name: "MMFixturesTests", dependencies: ["MMFixtures"]),
    .testTarget(name: "LedgerWebTests", dependencies: ["LedgerWeb"]),
    .testTarget(
      name: "LedgerAtlasMacUITests",
      dependencies: ["CSQLite", "LedgerCore", "LedgerStore", "MMImport", "LedgerAtlasMacUI", "LedgerWeb"]),
  ]
)

// Only the sandbox check needs the private extension APIs. Keep them out of normal builds.
if Context.environment["LEDGER_ATLAS_SANDBOX_PROBE"] == "1" {
  package.targets.append(
    .executableTarget(
      name: "SandboxProbe", dependencies: ["LedgerCore", "LedgerStore"],
      path: "scripts/ci/SandboxProbe"))
}
