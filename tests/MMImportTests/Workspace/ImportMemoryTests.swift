import Foundation
import Testing

@testable import MMImport

@Suite("Asking before an import this Mac has no memory for")
struct ImportMemoryTests {
  @Test func countsTheEntriesOfBothKindsOfBackupWithoutChangingThem() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "memory check? #\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let android = directory.appendingPathComponent("android.mmbak")
    try SyntheticV19Backup.write(to: android, marker: "a", changes: nil)
    let iPhone = directory.appendingPathComponent("iphone.mmbak")
    try SyntheticIPhoneBackup.write(to: iPhone, marker: "b", androidChanges: nil)
    let before = try Data(contentsOf: android)
    #expect(ImportMemory.entryCount(of: android) == 11)
    #expect((ImportMemory.entryCount(of: iPhone) ?? 0) > 0)
    #expect(try Data(contentsOf: android) == before)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 2)

    let other = directory.appendingPathComponent("other.mmbak")
    try Data("not a backup".utf8).write(to: other)
    #expect(ImportMemory.entryCount(of: other) == nil)
    #expect(ImportMemory.entryCount(of: directory.appendingPathComponent("gone")) == nil)
  }

  @Test func asksOnlyWhenTheMacHasTooLittleMemory() {
    let eight: UInt64 = 8 << 30
    #expect(ImportMemory.bytesNeeded(entries: 7_500, physicalMemory: eight) == nil)
    #expect(ImportMemory.bytesNeeded(entries: 30_000, physicalMemory: eight) == nil)
    #expect(ImportMemory.bytesNeeded(entries: 45_000, physicalMemory: eight) != nil)
    #expect(ImportMemory.bytesNeeded(entries: 45_000, physicalMemory: eight * 2) == nil)
    #expect(ImportMemory.bytesNeeded(entries: .max, physicalMemory: eight) == .max)
  }
}
