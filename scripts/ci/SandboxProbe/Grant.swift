import Darwin

// Only the unsandboxed copy issues extensions. Pass them through a pipe, never the job log.
func issueGrant(_ path: String) {
  typealias Issue =
    @convention(c) (
      UnsafePointer<CChar>, UnsafePointer<CChar>, UInt32
    ) -> UnsafeMutablePointer<CChar>?
  guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "sandbox_extension_issue_file"),
    let token = unsafeBitCast(symbol, to: Issue.self)("com.apple.app-sandbox.read-write", path, 0)
  else { exit(1) }
  print(String(cString: token))
  free(token)
}

func consumeGrant() {
  typealias Consume = @convention(c) (UnsafePointer<CChar>) -> Int64
  guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "sandbox_extension_consume"),
    let token = readLine(), unsafeBitCast(symbol, to: Consume.self)(token) >= 0
  else {
    print("Could not consume sandbox extension")
    exit(1)
  }
}
