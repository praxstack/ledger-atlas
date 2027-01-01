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

#if os(Linux)
  // The cloud machine: everything but the Mac app itself builds and runs its tests here, with
  // small stand-ins for the Apple modules (scripts/linux). On a Mac nothing below exists.
  let macOnly: Set = ["LedgerAtlasMacUI", "LedgerAtlasMac", "LedgerAtlasMacUITests"]
  package.products.removeAll { macOnly.contains($0.name) }
  package.targets.removeAll { macOnly.contains($0.name) }
  for target in package.targets where target.name != "CSQLite" {
    target.dependencies += ["LinuxDarwin", "CryptoKit", "Security"]
    target.linkerSettings = nil
    // "Darwin" in these sources means the stand-in. It can't have that name itself: the test
    // runner that SwiftPM writes would take it for a Mac. Foundation brings Darwin along there.
    target.swiftSettings = [
      .unsafeFlags([
        "-module-alias", "Darwin=LinuxDarwin", "-Xfrontend", "-import-module", "-Xfrontend",
        "LinuxDarwin",
      ] + (target.type == .test ? [] : ["-O"]))
    ]
    // SwiftPM looks for "Tests"; only a Mac's disk takes "tests" for the same folder.
    if target.type == .test { target.path = "tests/\(target.name)" }
  }
  package.targets += [
    .target(
      name: "CDarwin", path: "scripts/linux/CDarwin", linkerSettings: [.linkedLibrary("sqlite3")]),
    .target(name: "LinuxDarwin", dependencies: ["CDarwin"], path: "scripts/linux/LinuxDarwin"),
    .target(
      name: "CCrypto", path: "scripts/linux/CCrypto", linkerSettings: [.linkedLibrary("crypto")]),
    .target(name: "CryptoKit", dependencies: ["CCrypto"], path: "scripts/linux/CryptoKit"),
    .target(name: "Security", path: "scripts/linux/Security"),
  ]
  package.targets.first { $0.name == "CSQLite" }?.cSettings = [
    .define("st_birthtimespec", to: "st_atim")
  ]
#endif
