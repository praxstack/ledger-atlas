import Foundation
import LedgerStore

/// What the app says before and while it upgrades a ledger made by an earlier version.
package enum LedgerUpgradeWording {
  package static func name(of url: URL) -> String {
    url.deletingPathExtension().lastPathComponent
  }

  package static func title(name: String) -> String { "“\(name)” needs an upgrade" }

  /// Said before anything is written. The room needed is what `LedgerStoreLifecycle` asks for.
  package static func explanation(size: UInt64) -> String {
    let bytes = ByteCountFormatter.string(
      fromByteCount: Int64(clamping: LedgerStoreLifecycle.upgradeSpace(ledgerBytes: size)),
      countStyle: .file)
    return """
      It was saved by an earlier version of Ledger Atlas, and this version keeps ledgers in a newer format.

      First, an untouched copy of the ledger as it is now is saved beside it. The Backup screen lists that copy. If the upgrade can't finish, your ledger or that copy is still there as it was.

      Earlier versions of Ledger Atlas can't open the ledger after the upgrade. It needs up to \(bytes) of free space, and a large ledger can take a few minutes.
      """
  }

  /// Said when a backup from an earlier version is restored: the copy, then its upgrade.
  package static func olderBackup(size: UInt64) -> String {
    let bytes = ByteCountFormatter.string(
      fromByteCount: Int64(clamping: LedgerStoreLifecycle.copyAndUpgradeSpace(ledgerBytes: size)),
      countStyle: .file)
    return
      "This backup was saved by an earlier version of Ledger Atlas. A copy of it is upgraded to this version's format, and the original backup stays unchanged. That needs up to \(bytes) of free space, and a large ledger can take a few minutes."
  }

  package static func backupNotRead(_ error: any Error) -> String {
    (error as? CocoaError)?.code == .fileWriteOutOfSpace
      ? "There isn't enough free space on this Mac to read this backup. Free some space, then restore it again. Nothing was changed."
      : "The backup could not be read. The original is unchanged."
  }

  package static func noRoomToRestore(missing: UInt64) -> String {
    let bytes = ByteCountFormatter.string(
      fromByteCount: Int64(clamping: missing), countStyle: .file)
    return
      "There isn't enough free space on this Mac to restore this backup. Free \(bytes) more, then restore it again. Nothing was changed."
  }

  package static let importMustWait =
    "Import the backup once the ledger has opened. Nothing was imported."

  /// A file picked while the app was busy with something else that changed what is on screen.
  package static func pickAgain(_ url: URL) -> String {
    "“\(url.lastPathComponent)” was not opened, because Ledger Atlas was busy with something else. Choose Open Ledger to pick it again."
  }

  /// A picked ledger that was in the middle of a save when its app or Mac stopped.
  package static func unfinishedSave(_ url: URL) -> String {
    "“\(url.lastPathComponent)” was not opened, because the last save to it never finished. Open it in Ledger Atlas on the Mac where it was last used, which undoes that save, then copy it from there again. Nothing was changed."
  }

  package static func declined(name: String) -> String {
    "“\(name)” was not upgraded, so it wasn't opened. Nothing was changed. Open it again when you want to upgrade it."
  }

  package static func working(time: String) -> String {
    "A copy of the ledger as it was is kept beside it (\(time)). A large ledger can take a few minutes. Keep Ledger Atlas open until it finishes."
  }
}
