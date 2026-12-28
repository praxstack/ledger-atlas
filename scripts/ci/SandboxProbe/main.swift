import Foundation
import LedgerStore
import SQLite3

let action = CommandLine.arguments[1]
let path = CommandLine.arguments[2]
if action == "issue" {
  issueGrant(path)
  exit(0)
}

if action == "save" {
  guard open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600) == -1, errno == EPERM else {
    print("Expected creation to be denied before the grant")
    exit(1)
  }
}
consumeGrant()
let granted = URL(fileURLWithPath: path, isDirectory: false)
if action != "table" {
  #if DEBUG
    do {
      try LedgerReceiptTrust.$testingWithoutReceiptKeys.withValue(true) {
        try checkBackup(action, file: granted)
      }
      print("Sandbox backup check passed (\(action))")
      exit(0)
    } catch {
      let detail = (error as? Failure)?.description ?? String(describing: type(of: error))
      print("Sandbox backup check failed (\(action)): \(detail)")
      exit(1)
    }
  #else
    exit(1)
  #endif
}

var results: [(String, Bool, String)] = []

@MainActor func record(_ name: String, _ body: () throws -> Void) {
  do {
    try body()
    results.append((name, true, ""))
  } catch {
    let detail = (error as? Failure)?.description ?? "error \((error as NSError).code)"
    results.append((name, false, detail))
  }
}

struct Failure: Error, CustomStringConvertible {
  let description: String
}

func create(_ path: String) throws {
  let fd = open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
  guard fd >= 0 else { throw Failure(description: "errno \(errno)") }
  close(fd)
}

@MainActor func clearGrantedFile() throws {
  guard unlink(granted.path) == 0 || errno == ENOENT else {
    throw Failure(description: "unlink errno \(errno)")
  }
}

record("create the granted file") { try create(granted.path) }
record("write the granted file") { try Data("x".utf8).write(to: granted) }
record("create sibling <name>-journal") { try create(granted.path + "-journal") }
record("create sibling .tmp in the same folder") {
  try create(granted.deletingLastPathComponent().appendingPathComponent(".probe.tmp").path)
}
record("create sibling <name>.sha256") { try create(granted.path + ".sha256") }
record("itemReplacementDirectory temp + replaceItemAt the granted file") {
  let scratch = try FileManager.default.url(
    for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: granted, create: true)
  let temp = scratch.appendingPathComponent("probe.tmp")
  try Data("replaced".utf8).write(to: temp)
  _ = try FileManager.default.replaceItemAt(granted, withItemAt: temp)
  guard try String(contentsOf: granted, encoding: .utf8) == "replaced" else {
    throw Failure(description: "content not replaced")
  }
}
record("sqlite: create table + insert in the granted file (rollback journal)") {
  try clearGrantedFile()
  var db: OpaquePointer?
  let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
  guard sqlite3_open_v2(granted.path, &db, flags, nil) == SQLITE_OK
  else { throw Failure(description: "open: \(String(cString: sqlite3_errmsg(db)))") }
  defer { sqlite3_close(db) }
  for sql in ["CREATE TABLE t(x)", "BEGIN", "INSERT INTO t VALUES(1)", "COMMIT"] {
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
      throw Failure(description: "\(sql): \(String(cString: sqlite3_errmsg(db)))")
    }
  }
}
// Reuse the same grant for every new-file row.
let parent = granted.deletingLastPathComponent()
record("open the granted file's folder (O_RDONLY | O_DIRECTORY)") {
  let fd = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
  guard fd >= 0 else { throw Failure(description: "errno \(errno)") }
  close(fd)
}
for (label, access) in [("O_RDONLY", O_RDONLY), ("O_SEARCH", O_SEARCH)] {
  record("openat(\(label) folder, new granted leaf, O_CREAT | O_EXCL) and fsync folder") {
    try clearGrantedFile()
    let dir = open(parent.path, access | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard dir >= 0 else { throw Failure(description: "dir errno \(errno)") }
    defer { close(dir) }
    let flags = O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW
    let fd = openat(dir, granted.lastPathComponent, flags, 0o600)
    guard fd >= 0 else { throw Failure(description: "errno \(errno)") }
    defer { close(fd) }
    guard fsync(dir) == 0 else { throw Failure(description: "fsync errno \(errno)") }
  }
}
record("open(new granted path, O_CREAT | O_EXCL) then fsync") {
  try clearGrantedFile()
  let fd = open(granted.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
  guard fd >= 0 else { throw Failure(description: "errno \(errno)") }
  defer { close(fd) }
  guard fsync(fd) == 0 else { throw Failure(description: "fsync errno \(errno)") }
}
record("rename an app-storage temp onto a new granted path") {
  try clearGrantedFile()
  let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: temp) }
  try Data("z".utf8).write(to: temp)
  guard rename(temp.path, granted.path) == 0 else { throw Failure(description: "errno \(errno)") }
}
record("app storage: sqlite with journal in Application Support") {
  let support = try FileManager.default.url(
    for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
  var db: OpaquePointer?
  let path = support.appendingPathComponent(UUID().uuidString).path
  defer { unlink(path) }
  guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK
  else { throw Failure(description: "open: \(String(cString: sqlite3_errmsg(db)))") }
  defer { sqlite3_close(db) }
  for sql in ["CREATE TABLE IF NOT EXISTS t(x)", "BEGIN", "INSERT INTO t VALUES(1)", "COMMIT"] {
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
      throw Failure(description: "\(sql): \(String(cString: sqlite3_errmsg(db)))")
    }
  }
}
record("control: write outside any grant is denied") {
  do { try create(granted.path + ".outside") } catch { return }
  throw Failure(description: "unexpectedly allowed (sandbox not active?)")
}

consumeGrant()
let grantedDirectory = URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true)
record("granted folder: create, write, rename inside it") {
  let temp = grantedDirectory.appendingPathComponent(".backup.tmp")
  try create(temp.path)
  try Data("y".utf8).write(to: temp)
  guard rename(temp.path, grantedDirectory.appendingPathComponent("ledger.sqlite").path) == 0
  else { throw Failure(description: "rename errno \(errno)") }
}
record("granted folder: sqlite with journal") {
  var db: OpaquePointer?
  let path = grantedDirectory.appendingPathComponent("folder.sqlite").path
  guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK
  else { throw Failure(description: "open: \(String(cString: sqlite3_errmsg(db)))") }
  defer { sqlite3_close(db) }
  for sql in ["CREATE TABLE t(x)", "BEGIN", "INSERT INTO t VALUES(1)", "COMMIT"] {
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
      throw Failure(description: "\(sql): \(String(cString: sqlite3_errmsg(db)))")
    }
  }
}

print("| Operation | Allowed | Detail |\n|---|---|---|")
for (name, ok, detail) in results {
  let label = name.replacingOccurrences(of: "|", with: "&#124;")
  print("| \(label) | \(ok ? "yes" : "NO") | \(detail) |")
}
