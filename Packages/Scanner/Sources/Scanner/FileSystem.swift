import Foundation

/// Lists one folder at a time for `ScanEngine`. `LiveFileSystem` reads with `getattrlistbulk(2)`;
/// `MockFileSystem` answers from an in-memory tree for tests.
public protocol FileSystem: Sendable {
    /// A lister for one worker thread. Listers keep per-thread buffers and are never shared.
    func makeLister() -> any DirectoryLister
}

/// Lists directories for one worker thread. Not thread-safe; the engine creates one per thread.
public protocol DirectoryLister: AnyObject {
    /// The entries of the directory at `path`, excluding `.` and `..`. Throws `POSIXError`
    /// when the directory can't be opened or read.
    func list(_ path: String) throws -> [DirEntry]

    /// Metadata for the item at `path` itself (used for the scan root).
    func info(_ path: String) throws -> DirEntry
}

/// One directory entry. Plain values only, so listings can move between threads.
public struct DirEntry: Sendable, Equatable {
    /// The entry's type. The scan descends into folders only.
    public enum Kind: UInt8, Sendable {
        case file
        case directory
        case symlink
        /// Sockets, FIFOs and device nodes. Never descended into; they hold no data blocks.
        case other
    }

    public var name: String
    public var kind: Kind
    /// Bytes allocated on disk across all forks. 0 for directories.
    public var allocatedSize: Int64
    /// Content modification time in seconds since 1970, clamped to `Int32`.
    public var modificationTime: Int32
    /// The device the entry lives on. With `fileID` it identifies a hardlinked file.
    public var deviceID: Int32
    public var fileID: UInt64
    /// Hard link count for files. Only files with a count above 1 go through hardlink dedup.
    public var linkCount: UInt32
    /// Another filesystem is mounted on this directory.
    public var isMountPoint: Bool
    /// APFS reports the file may share blocks with a clone.
    public var mayShareBlocks: Bool
    /// The errno hit while reading this entry's attributes, 0 when it read cleanly. A failed
    /// entry may be missing its type and size, so the scan records it as unreadable.
    public var readError: Int32

    /// An entry with every attribute the scan reads; the defaults describe a plain file.
    public init(
        name: String,
        kind: Kind,
        allocatedSize: Int64 = 0,
        modificationTime: Int32 = 0,
        deviceID: Int32 = 0,
        fileID: UInt64 = 0,
        linkCount: UInt32 = 1,
        isMountPoint: Bool = false,
        mayShareBlocks: Bool = false,
        readError: Int32 = 0
    ) {
        self.name = name
        self.kind = kind
        self.allocatedSize = allocatedSize
        self.modificationTime = modificationTime
        self.deviceID = deviceID
        self.fileID = fileID
        self.linkCount = linkCount
        self.isMountPoint = isMountPoint
        self.mayShareBlocks = mayShareBlocks
        self.readError = readError
    }
}

extension POSIXError {
    /// The current `errno` as a `POSIXError`.
    static var current: POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
