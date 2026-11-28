import Darwin
import Foundation

/// The production `FileSystem`. It lists folders with `getattrlistbulk(2)`, many entries per call.
/// Each worker thread gets its own `BulkLister` and buffer, so threads list folders in parallel.
public struct LiveFileSystem: FileSystem {
    public init() {}

    /// A new lister with its own read buffer, for one worker thread.
    public func makeLister() -> any DirectoryLister {
        BulkLister()
    }
}

/// One thread's `getattrlistbulk` reader. Parses each entry by its returned-attributes
/// bitmap, so an attribute the filesystem doesn't supply is skipped instead of misread.
final class BulkLister: DirectoryLister {
    private static let bufferSize = 256 * 1024
    private static let returnedAttrs: attrgroup_t = 0x8000_0000 // ATTR_CMN_RETURNED_ATTRS

    private let buffer: UnsafeMutableRawPointer
    private var attributes: attrlist

    /// Allocates the read buffer and builds the attribute request every call reuses.
    init() {
        buffer = UnsafeMutableRawPointer.allocate(byteCount: Self.bufferSize, alignment: 8)
        attributes = attrlist()
        attributes.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        // ATTR_CMN_ERROR makes a failed entry come back flagged instead of half-filled.
        attributes.commonattr = Self.returnedAttrs | attrgroup_t(ATTR_CMN_ERROR)
            | attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_DEVID) | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_MODTIME) | attrgroup_t(ATTR_CMN_FILEID)
        attributes.dirattr = attrgroup_t(ATTR_DIR_MOUNTSTATUS)
        attributes.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT) | attrgroup_t(ATTR_FILE_ALLOCSIZE)
        // With FSOPT_ATTR_CMN_EXTENDED, forkattr carries the extended common attributes.
        attributes.forkattr = attrgroup_t(ATTR_CMNEXT_EXT_FLAGS)
    }

    deinit {
        buffer.deallocate()
    }

    /// Every entry of the folder at `path`, read in batches into this lister's buffer.
    func list(_ path: String) throws -> [DirEntry] {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError.current }
        defer { close(fd) }

        var entries: [DirEntry] = []
        while true {
            let count = getattrlistbulk(fd, &attributes, buffer, Self.bufferSize, UInt64(FSOPT_ATTR_CMN_EXTENDED))
            if count < 0 { throw POSIXError.current }
            if count == 0 { break }
            var cursor = UnsafeRawPointer(buffer)
            for _ in 0..<count {
                let length = Int(cursor.loadUnaligned(as: UInt32.self))
                entries.append(Self.parse(cursor))
                cursor += length
            }
        }
        return entries
    }

    /// `lstat` of `path` itself, so a symlink root is reported as a symlink, not followed.
    func info(_ path: String) throws -> DirEntry {
        var st = stat()
        guard lstat(path, &st) == 0 else { throw POSIXError.current }
        let kind: DirEntry.Kind
        switch st.st_mode & S_IFMT {
        case S_IFDIR: kind = .directory
        case S_IFREG: kind = .file
        case S_IFLNK: kind = .symlink
        default: kind = .other
        }
        return DirEntry(
            name: (path as NSString).lastPathComponent,
            kind: kind,
            allocatedSize: kind == .file ? Int64(st.st_blocks) * 512 : 0,
            modificationTime: clampedSeconds(st.st_mtimespec.tv_sec),
            deviceID: st.st_dev,
            fileID: st.st_ino,
            linkCount: UInt32(st.st_nlink)
        )
    }

    /// Decode one packed entry. Attributes appear in bit order within each group, and only
    /// the ones flagged in the entry's `attribute_set_t` are present.
    static func parse(_ entry: UnsafeRawPointer) -> DirEntry {
        var p = entry + 4
        let returned = p.loadUnaligned(as: attribute_set_t.self)
        p += MemoryLayout<attribute_set_t>.size

        var result = DirEntry(name: "", kind: .other)
        // getattrlistbulk(2) puts the error first, ahead of the other common attributes.
        if returned.commonattr & attrgroup_t(ATTR_CMN_ERROR) != 0 {
            result.readError = Int32(bitPattern: p.loadUnaligned(as: UInt32.self))
            p += MemoryLayout<UInt32>.size
        }
        if returned.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 {
            let ref = p.loadUnaligned(as: attrreference_t.self)
            result.name = String(cString: (p + Int(ref.attr_dataoffset)).assumingMemoryBound(to: CChar.self))
            p += MemoryLayout<attrreference_t>.size
        }
        if returned.commonattr & attrgroup_t(ATTR_CMN_DEVID) != 0 {
            result.deviceID = p.loadUnaligned(as: Int32.self)
            p += MemoryLayout<Int32>.size
        }
        if returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 {
            switch p.loadUnaligned(as: UInt32.self) {
            case UInt32(VREG.rawValue): result.kind = .file
            case UInt32(VDIR.rawValue): result.kind = .directory
            case UInt32(VLNK.rawValue): result.kind = .symlink
            default: result.kind = .other
            }
            p += MemoryLayout<UInt32>.size
        }
        if returned.commonattr & attrgroup_t(ATTR_CMN_MODTIME) != 0 {
            result.modificationTime = clampedSeconds(p.loadUnaligned(as: timespec.self).tv_sec)
            p += MemoryLayout<timespec>.size
        }
        if returned.commonattr & attrgroup_t(ATTR_CMN_FILEID) != 0 {
            result.fileID = p.loadUnaligned(as: UInt64.self)
            p += MemoryLayout<UInt64>.size
        }
        if returned.dirattr & attrgroup_t(ATTR_DIR_MOUNTSTATUS) != 0 {
            result.isMountPoint = p.loadUnaligned(as: UInt32.self) & UInt32(DIR_MNTSTATUS_MNTPOINT) != 0
            p += MemoryLayout<UInt32>.size
        }
        if returned.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT) != 0 {
            result.linkCount = p.loadUnaligned(as: UInt32.self)
            p += MemoryLayout<UInt32>.size
        }
        if returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0 {
            result.allocatedSize = p.loadUnaligned(as: Int64.self)
            p += MemoryLayout<Int64>.size
        }
        if returned.forkattr & attrgroup_t(ATTR_CMNEXT_EXT_FLAGS) != 0 {
            result.mayShareBlocks = p.loadUnaligned(as: UInt64.self) & UInt64(EF_MAY_SHARE_BLOCKS) != 0
        }
        return result
    }
}

/// Seconds since 1970 clamped into `Int32`, the width `NodeRecord.mtime` stores.
func clampedSeconds(_ seconds: Int) -> Int32 {
    Int32(clamping: seconds)
}
