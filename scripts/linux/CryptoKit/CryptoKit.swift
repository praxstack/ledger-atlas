// Linux only. The part of CryptoKit that Ledger Atlas uses: SHA-256 and its HMAC, by OpenSSL.
// It has CryptoKit's name so the sources compile unchanged; Swift Crypto would clash with that.
import CCrypto
import Foundation

public struct SHA256: Sendable {
  public struct Digest: Sequence, Hashable, Sendable, ContiguousBytes {
    fileprivate let bytes: [UInt8]
    public static var byteCount: Int { 32 }
    public func makeIterator() -> IndexingIterator<[UInt8]> { bytes.makeIterator() }
    public func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
      try bytes.withUnsafeBytes(body)
    }
  }

  private var state = SHA256_CTX()

  public init() { linux_sha256_init(&state) }

  public mutating func update(bufferPointer: UnsafeRawBufferPointer) {
    guard let base = bufferPointer.baseAddress, !bufferPointer.isEmpty else { return }
    linux_sha256_update(&state, base, bufferPointer.count)
  }

  public mutating func update<D: DataProtocol>(data: D) {
    for region in data.regions { region.withUnsafeBytes { update(bufferPointer: $0) } }
  }

  /// As in CryptoKit, the hasher itself isn't used up: it can take more bytes afterwards.
  public func finalize() -> Digest {
    var copy = state
    var bytes = [UInt8](repeating: 0, count: 32)
    linux_sha256_final(&copy, &bytes)
    return Digest(bytes: bytes)
  }

  public static func hash<D: DataProtocol>(data: D) -> Digest {
    var hasher = SHA256()
    hasher.update(data: data)
    return hasher.finalize()
  }
}

public struct SymmetricKey: Sendable {
  fileprivate let bytes: [UInt8]
  public init<D: ContiguousBytes>(data: D) { bytes = data.withUnsafeBytes { Array($0) } }
}

/// `HMAC<SHA256>` (RFC 2104) is the only use.
public enum HMAC<Hash> {}
extension HMAC where Hash == SHA256 {
  public static func authenticationCode<D: DataProtocol>(for data: D, using key: SymmetricKey) -> SHA256.Digest {
    var block = key.bytes.count > 64 ? Array(SHA256.hash(data: key.bytes)) : key.bytes
    block += [UInt8](repeating: 0, count: 64 - block.count)
    var inner = SHA256()
    inner.update(data: block.map { $0 ^ 0x36 })
    inner.update(data: data)
    var outer = SHA256()
    outer.update(data: block.map { $0 ^ 0x5c })
    outer.update(data: Array(inner.finalize()))
    return outer.finalize()
  }
}
