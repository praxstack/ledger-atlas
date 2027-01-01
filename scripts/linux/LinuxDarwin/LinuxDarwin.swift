// Linux only. Gives the sources the macOS names they use, so they compile unchanged.
@_exported import Glibc
import CDarwin

public let RENAME_SWAP: Int32 = 2
public let RENAME_EXCL: Int32 = 4
public let O_SEARCH = O_RDONLY

public func renameatx_np(
  _ fromFD: Int32, _ from: UnsafePointer<CChar>, _ toFD: Int32, _ to: UnsafePointer<CChar>, _ flags: UInt32
) -> Int32 {
  linux_renameatx_np(fromFD, from, toFD, to, flags)
}

public struct statfs {
  public var f_bavail: UInt64 = 0
  public var f_bsize: UInt32 = 0
  public init() {}
}

public func fstatfs(_ descriptor: Int32, _ value: inout statfs) -> Int32 {
  linux_volume_space(descriptor, &value.f_bavail, &value.f_bsize)
}

extension stat {
  public var st_mtimespec: timespec { st_mtim }
  public var st_ctimespec: timespec { st_ctim }
  public var st_atimespec: timespec { st_atim }
  /// CDarwin's fstat and lstat put the creation time here.
  public var st_birthtimespec: timespec { st_atim }
}
