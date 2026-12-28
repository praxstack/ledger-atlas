import AppKit
import SwiftUI

let words = ["Daily", "Calendar", "Monthly"]
struct Variant: View {
  let name: String
  @State var mode = "Daily"
  var choices: some View {
    Picker("View", selection: $mode) { ForEach(words, id: \.self) { Text($0).tag($0) } }
  }
  @ViewBuilder var control: some View {
    switch name {
    case "A picker hidden": choices.pickerStyle(.menu).labelsHidden().fixedSize()
    case "B menu text": Menu { choices } label: { Text(mode) }.fixedSize()
    case "C B+titleAndIcon": Menu { choices } label: { Text(mode) }.labelStyle(.titleAndIcon).fixedSize()
    case "D menu label+titleAndIcon":
      Menu { choices } label: { Label(mode, systemImage: "calendar") }.labelStyle(.titleAndIcon).fixedSize()
    case "E picker+titleAndIcon":
      choices.pickerStyle(.menu).labelsHidden().labelStyle(.titleAndIcon).fixedSize()
    case "F menu plain custom":
      Menu { choices } label: {
        HStack { Text(mode); Image(systemName: "chevron.down") }.padding(.horizontal, 10)
      }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
    case "G menu titleOnly": Menu { choices } label: { Label(mode, systemImage: "calendar") }.labelStyle(.titleOnly).fixedSize()
    default: choices.pickerStyle(.menu).fixedSize()
    }
  }
  var body: some View {
    NavigationStack {
      Text(name).frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("T")
        .toolbar {
          ToolbarItem(placement: .principal) { control }
          ToolbarItem { Button {} label: { Label("Edit", systemImage: "pencil") }.labelStyle(.titleAndIcon) }
        }
    }
  }
}
@MainActor final class Delegate: NSObject, NSApplicationDelegate {
  var windows: [NSWindow] = []
  func applicationDidFinishLaunching(_ n: Notification) {
    let names = [
      "A picker hidden", "B menu text", "C B+titleAndIcon", "D menu label+titleAndIcon",
      "E picker+titleAndIcon", "F menu plain custom", "G menu titleOnly", "H picker label shown",
    ]
    for (i, name) in names.enumerated() {
      let w = NSWindow(
        contentRect: NSRect(x: 10 + (i % 2) * 505, y: 560 - (i / 2) * 150, width: 490, height: 130),
        styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
      w.contentViewController = NSHostingController(rootView: Variant(name: name))
      w.setFrame(NSRect(x: 10 + (i % 2) * 505, y: 560 - (i / 2) * 150, width: 490, height: 140), display: true)
      w.orderFrontRegardless()
      windows.append(w)
    }
    NSApp.activate()
  }
}
MainActor.assumeIsolated {
  let app = NSApplication.shared
  app.setActivationPolicy(.regular)
  let delegate = Delegate()
  app.delegate = delegate
  app.run()
}
