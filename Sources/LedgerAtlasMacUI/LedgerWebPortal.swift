import AppKit
import Foundation
import LedgerWeb
@preconcurrency import Network

/// Where the phone and iPad view listens.
public enum LedgerWebPortalScope: String, CaseIterable, Equatable, Sendable, Identifiable {
  /// The loopback address: only a browser on this Mac can open it.
  case thisMac
  /// The Mac's private address on its Wi-Fi or Ethernet, so a phone or iPad on the same home
  /// network can open it. Never offered on any other address.
  case homeNetwork

  public var id: Self { self }

  public var title: String {
    switch self {
    case .thisMac: "This Mac only"
    case .homeNetwork: "Phone & iPad on this Wi-Fi"
    }
  }
}

/// Builds the page for a route. It runs for paired devices only, off the main thread.
public typealias LedgerWebPageSource = @Sendable (LedgerWebRoute) async -> LedgerWebPage

/// The read-only web server behind the phone and iPad view (ADR 0013). It listens on one
/// address only (loopback, or the Mac's private home-network address; never every address),
/// drops connections from anywhere but this Mac and private home-network addresses, and hands
/// each request to `LedgerWebGate`, which holds every HTTP rule. It stops on sleep and after
/// `idleTimeout` with no page served.
public final class LedgerWebPortal: @unchecked Sendable {
  public enum Error: Swift.Error, Equatable, Sendable {
    case alreadyRunning
    case couldNotBind
    /// Home network was asked for and the Mac has no private Wi-Fi or Ethernet address.
    case noHomeNetwork
  }

  /// Biggest request head read. GET requests from a browser are a few hundred bytes.
  static let maximumRequestBytes = 16 * 1024

  private let queue = DispatchQueue(label: "com.praxstack.ledgeratlas.web-portal")
  private let idleTimeout: TimeInterval
  private let homeAddress: @Sendable () -> String?
  private let lock = NSLock()
  private var listener: NWListener?
  private var idleWork: DispatchWorkItem?
  private var observer: NSObjectProtocol?
  private var gate: LedgerWebGate?
  private var source: LedgerWebPageSource?
  private var endpointURL: URL?

  public init(
    idleTimeout: TimeInterval = 900,
    homeAddress: @escaping @Sendable () -> String? = { LedgerWebAddress.homeNetworkIPv4() }
  ) {
    self.idleTimeout = max(1, idleTimeout)
    self.homeAddress = homeAddress
    observer = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.willSleepNotification, object: nil, queue: nil
    ) { [weak self] _ in
      self?.stop()
    }
  }

  deinit {
    if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    stop()
  }

  /// The pairing address while running: open it (or scan it) to pair a device.
  public var url: URL? { lock.withLock { endpointURL } }

  /// Called after the portal stops for any reason: a request, sleep, or the idle timeout.
  public var onStop: (@Sendable () -> Void)?

  @MainActor
  public func start(scope: LedgerWebPortalScope, pages: @escaping LedgerWebPageSource) async throws -> URL {
    guard lock.withLock({ listener == nil }) else { throw Error.alreadyRunning }
    let host: IPv4Address
    switch scope {
    case .thisMac:
      host = .loopback
    case .homeNetwork:
      guard let address = homeAddress(), LedgerWebAddress.isPrivateIPv4(address),
        let parsed = IPv4Address(address)
      else { throw Error.noHomeNetwork }
      host = parsed
    }
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(host), port: .any)
    let listener: NWListener
    do {
      listener = try NWListener(using: parameters)
    } catch {
      throw Error.couldNotBind
    }
    lock.withLock {
      self.listener = listener
      self.source = pages
    }
    return try await withCheckedThrowingContinuation { continuation in
      let gate = PortalContinuationGate()
      listener.stateUpdateHandler = { [weak self, weak listener] state in
        guard let self else { return }
        switch state {
        case .ready:
          guard let port = listener?.port, gate.claim() else { return }
          let web = LedgerWebGate(authority: "\(Self.dotted(host)):\(port.rawValue)")
          self.lock.withLock {
            self.gate = web
            self.endpointURL = web.pairingURL
          }
          self.armIdleTimer()
          continuation.resume(returning: web.pairingURL)
        case .failed, .cancelled:
          // Cancelled covers a stop() that lands before the listener is ready.
          guard gate.claim() else { return }
          self.stop()
          continuation.resume(throwing: Error.couldNotBind)
        default:
          break
        }
      }
      listener.newConnectionHandler = { [weak self] connection in
        self?.accept(connection)
      }
      listener.start(queue: self.queue)
    }
  }

  public func stop() {
    let wasRunning: Bool = lock.withLock {
      let running = listener != nil
      listener?.cancel()
      listener = nil
      idleWork?.cancel()
      idleWork = nil
      endpointURL = nil
      gate?.forgetSessions()
      gate = nil
      source = nil
      return running
    }
    if wasRunning { onStop?() }
  }

  /// "192.168.1.20" for an address; `IPv4Address`'s description can carry an interface suffix.
  static func dotted(_ address: IPv4Address) -> String {
    address.rawValue.map(String.init).joined(separator: ".")
  }

  /// The peer's address as text, without any "%interface" suffix, or nil when it is not an IP
  /// address.
  static func peerAddress(_ endpoint: NWEndpoint) -> String? {
    guard case let .hostPort(host, _) = endpoint else { return nil }
    switch host {
    case let .ipv4(address): return dotted(address)
    case let .ipv6(address):
      let text = "\(address)"
      return String(text.split(separator: "%").first ?? Substring(text))
    default: return nil
    }
  }

  private func accept(_ connection: NWConnection) {
    // Only this Mac and private home-network addresses get an answer.
    guard let peer = Self.peerAddress(connection.endpoint), LedgerWebAddress.isLocalPeer(peer) else {
      connection.cancel()
      return
    }
    connection.stateUpdateHandler = { [weak self, weak connection] state in
      guard let self, let connection else { return }
      if case .ready = state { self.receive(on: connection, buffered: Data()) }
    }
    connection.start(queue: queue)
  }

  private func receive(on connection: NWConnection, buffered: Data) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maximumRequestBytes) {
      [weak self, weak connection] data, _, isComplete, error in
      guard let self, let connection else { return }
      var request = buffered
      if let data { request.append(data) }
      let headEnded = request.range(of: Data("\r\n\r\n".utf8)) != nil
      if !headEnded, !isComplete, error == nil, request.count < Self.maximumRequestBytes {
        self.receive(on: connection, buffered: request)
        return
      }
      guard let (gate, source) = self.lock.withLock({ () -> (LedgerWebGate, LedgerWebPageSource)? in
        guard let gate = self.gate, let source = self.source else { return nil }
        return (gate, source)
      }) else {
        connection.cancel()
        return
      }
      let text = String(decoding: request.prefix(Self.maximumRequestBytes), as: UTF8.self)
      Task {
        let answer = await gate.respond(to: text, page: source)
        let reply = answer.response.serialized(includeBody: answer.includeBody)
        connection.send(content: reply, completion: .contentProcessed { [weak self, weak connection] _ in
          connection?.cancel()
          if answer.response.status == 200 { self?.armIdleTimer() }
        })
      }
    }
  }

  private func armIdleTimer() {
    let work = DispatchWorkItem { [weak self] in self?.stop() }
    lock.withLock {
      idleWork?.cancel()
      idleWork = work
    }
    queue.asyncAfter(deadline: .now() + idleTimeout, execute: work)
  }
}

private final class PortalContinuationGate: @unchecked Sendable {
  private let lock = NSLock()
  private var resumed = false

  func claim() -> Bool {
    lock.withLock {
      guard !resumed else { return false }
      resumed = true
      return true
    }
  }
}
