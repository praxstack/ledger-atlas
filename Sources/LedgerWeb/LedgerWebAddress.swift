import Foundation

#if canImport(Darwin)
  import Darwin
#elseif canImport(Glibc)
  import Glibc
#endif

/// Where the phone and iPad view may listen. Only private home-network addresses qualify, so
/// the view is never offered on an address the internet can reach.
public enum LedgerWebAddress {
  /// True for an IPv4 address in a private range (RFC 1918): 10/8, 172.16/12, 192.168/16.
  /// Link-local (169.254/16) is left out: it is what a Mac falls back to without a working
  /// network, and a phone cannot open such an address reliably.
  public static func isPrivateIPv4(_ address: String) -> Bool {
    let octets = address.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
    guard octets.count == 4, octets.allSatisfy({ $0 != nil && (0...255).contains($0!) }) else { return false }
    let a = octets[0]!, b = octets[1]!
    return a == 10 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168)
  }

  /// True when a request comes from this Mac or the home network: loopback or a private
  /// address. The listener drops any other connection before reading it.
  public static func isLocalPeer(_ address: String) -> Bool {
    let plain = address.hasPrefix("::ffff:") ? String(address.dropFirst(7)) : address
    return plain == "127.0.0.1" || plain == "::1" || isPrivateIPv4(plain)
  }

  /// The Mac's private IPv4 address on its Wi-Fi or Ethernet, preferring the first `en`
  /// interface (Wi-Fi on a MacBook), or nil when it is on no home network.
  public static func homeNetworkIPv4() -> String? {
    candidates().first?.address
  }

  struct Candidate: Equatable {
    let interface: String
    let address: String
  }

  /// Up, running, non-loopback IPv4 interfaces with a private address, `en` ones first.
  static func candidates() -> [Candidate] {
    var found: [Candidate] = []
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return [] }
    defer { freeifaddrs(list) }
    var cursor: UnsafeMutablePointer<ifaddrs>? = first
    while let entry = cursor {
      defer { cursor = entry.pointee.ifa_next }
      let flags = Int32(entry.pointee.ifa_flags)
      guard flags & Int32(IFF_UP) != 0, flags & Int32(IFF_RUNNING) != 0, flags & Int32(IFF_LOOPBACK) == 0,
        let socketAddress = entry.pointee.ifa_addr, socketAddress.pointee.sa_family == sa_family_t(AF_INET)
      else { continue }
      let name = String(cString: entry.pointee.ifa_name)
      var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
      let address: String? = socketAddress.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
        var raw = pointer.pointee.sin_addr
        guard inet_ntop(AF_INET, &raw, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
        return String(cString: buffer)
      }
      if let address, isPrivateIPv4(address) { found.append(Candidate(interface: name, address: address)) }
    }
    return order(found)
  }

  /// `en` interfaces first (en0 before en1), then the rest by name.
  static func order(_ candidates: [Candidate]) -> [Candidate] {
    candidates.sorted { lhs, rhs in
      let left = lhs.interface.hasPrefix("en"), right = rhs.interface.hasPrefix("en")
      if left != right { return left }
      return lhs.interface.localizedStandardCompare(rhs.interface) == .orderedAscending
    }
  }
}
