import AppKit
import UniformTypeIdentifiers

MainActor.assumeIsolated {
  func type(_ ext: String, _ parent: UTType? = nil) -> UTType {
    parent.map { UTType(filenameExtension: ext, conformingTo: $0)! } ?? UTType(filenameExtension: ext)!
  }
  func say(_ s: String) { FileHandle.standardOutput.write(Data((s + "\n").utf8)) }
  for t in [UTType.database, .data, type("sqlite"), type("sqlite", .database), type("ledgerpackage"), type("ledgerkey", .plainText)] {
    say("type \(t.identifier) dynamic=\(t.isDynamic) ext=\(t.preferredFilenameExtension ?? "-") tags=\(t.tags[.filenameExtension] ?? [])")
  }
  let variants: [(String, [UTType]?, String)] = [
    ("A now", [.database, .data], "a.sqlite"),
    ("B no extension", [.database, .data], "b"),
    ("C sqlite", [type("sqlite")], "c.sqlite"),
    ("D sqlite as database", [type("sqlite", .database)], "d.sqlite"),
    ("E sqlite+data", [type("sqlite"), .data], "e.sqlite"),
    ("F no types", nil, "f.sqlite"),
    ("G package", [type("ledgerpackage"), .data], "g.ledgerpackage"),
    ("H key", [type("ledgerkey", .plainText), .plainText], "h.ledgerkey"),
    ("I data only", [.data], "i.sqlite"),
    ("J pdf", [.pdf], "j.pdf"),
    ("K xlsx", [type("xlsx")], "k.xlsx"),
    ("L csv", [type("csv")], "l.csv"),
    ("M json", [.json], "m.json"),
  ]
  let app = NSApplication.shared
  app.setActivationPolicy(.regular)
  RunLoop.main.perform {
    MainActor.assumeIsolated {
      app.activate()
      for (name, types, file) in variants {
        let panel = NSSavePanel()
        if let types { panel.allowedContentTypes = types }
        panel.nameFieldStringValue = file
        say("asking \(name)")
        let answer = panel.runModal()
        say("result \(name): \(file) -> \(answer == .OK ? panel.url?.lastPathComponent ?? "-" : "cancelled")")
      }
      exit(0)
    }
  }
  app.run()
}
