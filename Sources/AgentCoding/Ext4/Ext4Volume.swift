import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Userland ext4 reader
//
// A dependency-free, read-only ext4 (and ext2/ext3) parser so the host can open
// a guest's `.img` disk without mounting it — macOS has no native ext4 support.
// The image may be a raw filesystem or a partitioned disk (MBR/GPT); we locate
// the ext4 superblock either way. The matching best-effort writer lives in
// Ext4Writer.swift, and fsck integration in Ext4Fsck.swift.
//
// On-disk layout references: the ext4 disk-format spec (kernel
// Documentation/filesystems/ext4/). All multi-byte fields are little-endian.

enum Ext4Error: Error, CustomStringConvertible {
    case open(String)
    case io(String)
    case notExt4                       // no ext4 superblock found anywhere
    case unsupported(String)           // a feature we don't parse
    case badInode(UInt32)
    case notADirectory(String)
    case notFound(String)
    /// Past what this reader takes on (`Ext4Volume.maxDirectoryBytes`,
    /// `maxDirectoryEntries`): not known to be corrupt, just not checked.
    case tooLarge(UInt32)

    var description: String {
        switch self {
        case .open(let m): return "cannot open image: \(m)"
        case .io(let m): return "I/O error: \(m)"
        case .notExt4: return "no ext4 filesystem found in this image"
        case .unsupported(let m): return "unsupported ext4 feature: \(m)"
        case .badInode(let n): return "corrupt inode \(n)"
        case .notADirectory(let p): return "not a directory: \(p)"
        case .notFound(let p): return "no such file: \(p)"
        case .tooLarge(let n): return "directory inode \(n) is too large to read here"
        }
    }
}

// MARK: On-disk structures (only the fields we use)

/// The ext4 superblock (1024 bytes at offset 1024 into the filesystem).
struct Ext4Superblock {
    let inodesCount: UInt32
    let blocksCount: UInt64
    let blockSize: Int            // 1024 << s_log_block_size
    let blocksPerGroup: UInt32
    let inodesPerGroup: UInt32
    let firstDataBlock: UInt32    // 1 for 1K blocks, else 0
    let firstIno: UInt32
    let inodeSize: Int
    let featureCompat: UInt32
    let featureIncompat: UInt32
    let featureRoCompat: UInt32
    let descSize: Int             // group-descriptor size (32, or 64 for 64bit)
    let state: UInt16             // bit0 = cleanly unmounted, bit1 = errors seen
    let volumeName: String
    let uuid: [UInt8]             // s_uuid (16 bytes), for the checksum seed
    let checksumSeedRaw: UInt32   // s_checksum_seed (valid only with CSUM_SEED)
    let journalInum: UInt32       // s_journal_inum (normally 8)
    let lastOrphan: UInt32        // s_last_orphan (head of the orphan chain)

    // compat feature bits
    static let COMPAT_HAS_JOURNAL: UInt32 = 0x0004
    // incompat feature bits
    static let INCOMPAT_FILETYPE:  UInt32 = 0x0002
    static let INCOMPAT_RECOVER:   UInt32 = 0x0004   // journal needs replay
    static let INCOMPAT_EXTENTS:   UInt32 = 0x0040
    static let INCOMPAT_64BIT:     UInt32 = 0x0080
    static let INCOMPAT_CSUM_SEED: UInt32 = 0x2000
    // ro_compat feature bits
    static let ROCOMPAT_METADATA_CSUM: UInt32 = 0x0400

    var is64Bit: Bool { featureIncompat & Ext4Superblock.INCOMPAT_64BIT != 0 }
    var hasFiletype: Bool { featureIncompat & Ext4Superblock.INCOMPAT_FILETYPE != 0 }
    var needsRecovery: Bool { featureIncompat & Ext4Superblock.INCOMPAT_RECOVER != 0 }
    var hasMetadataCsum: Bool { featureRoCompat & Ext4Superblock.ROCOMPAT_METADATA_CSUM != 0 }
    var hasCsumSeed: Bool { featureIncompat & Ext4Superblock.INCOMPAT_CSUM_SEED != 0 }
    var hasJournal: Bool { featureCompat & Ext4Superblock.COMPAT_HAS_JOURNAL != 0 }
    var hasErrors: Bool { state & 0x2 != 0 }

    /// The fs-wide checksum seed used by metadata_csum: either stored explicitly
    /// (CSUM_SEED feature) or derived from the volume UUID.
    var csumSeed: UInt32 {
        hasCsumSeed ? checksumSeedRaw : Crc32c.hash(0xFFFF_FFFF, uuid)
    }
    var groupCount: Int {
        let span = blocksCount - UInt64(firstDataBlock), per = UInt64(blocksPerGroup)
        return Int(span / per + (span % per == 0 ? 0 : 1))
    }
    /// Far past any real filesystem (a 1 PiB one with 128 MiB groups has
    /// 8 Mi): what a superblock may claim before it's refused. The GDT read
    /// and the per-group table are sized by it.
    static let maxGroups: UInt64 = 1 << 24
    var isClean: Bool { state & 0x1 != 0 }

    init?(_ b: [UInt8]) {
        guard b.count >= 1024, le16(b, 56) == 0xEF53 else { return nil }
        inodesCount = le32(b, 0)
        let blkLo = UInt64(le32(b, 4))
        let logBS = le32(b, 24)
        // Every field is the image's word: ext4 blocks are 1–64 KiB, and a
        // superblock that says otherwise is refused here rather than
        // trapping (a shift, a division by zero) further on.
        guard logBS <= 6, le32(b, 32) > 0, le32(b, 40) > 0 else { return nil }
        blockSize = 1024 << logBS
        blocksPerGroup = le32(b, 32)
        inodesPerGroup = le32(b, 40)
        firstDataBlock = le32(b, 20)
        firstIno = le32(b, 84)
        let isz = Int(le16(b, 88))
        inodeSize = isz == 0 ? 128 : isz
        featureCompat = le32(b, 92)
        featureIncompat = le32(b, 96)
        featureRoCompat = le32(b, 100)
        let dsz = Int(le16(b, 254))
        guard dsz <= 1024 else { return nil }   // EXT4_MAX_DESC_SIZE
        state = le16(b, 58)
        uuid = Array(b[104..<120])            // s_uuid @0x68, 16 bytes
        checksumSeedRaw = le32(b, 0x270)      // s_checksum_seed
        journalInum = le32(b, 0xE0)           // s_journal_inum
        lastOrphan = le32(b, 0xE8)            // s_last_orphan
        // 64-bit block count
        let blkHi = (featureIncompat & Ext4Superblock.INCOMPAT_64BIT != 0) ? UInt64(le32(b, 0x150)) : 0
        blocksCount = blkLo | (blkHi << 32)
        guard blocksCount > UInt64(firstDataBlock),
              (blocksCount - UInt64(firstDataBlock)) / UInt64(blocksPerGroup) < Self.maxGroups else { return nil }
        descSize = (featureIncompat & Ext4Superblock.INCOMPAT_64BIT != 0)
            ? (dsz < 32 ? 32 : dsz) : 32
        // volume name @ 120, 16 bytes, NUL-padded
        var name = [UInt8]()
        for i in 120..<136 where i < b.count { if b[i] == 0 { break }; name.append(b[i]) }
        volumeName = String(decoding: name, as: UTF8.self)
    }
}

/// One inode, with its raw bytes kept for i_block region parsing.
struct Ext4Inode {
    let ino: UInt32
    let mode: UInt16
    let size: UInt64
    let flags: UInt32
    let links: UInt16
    let raw: [UInt8]              // full inode record (>= 128 bytes)

    static let EXTENTS_FL:     UInt32 = 0x0008_0000
    static let INLINE_DATA_FL: UInt32 = 0x1000_0000

    var isDir: Bool     { mode & 0xF000 == 0x4000 }
    var isRegular: Bool { mode & 0xF000 == 0x8000 }
    var isSymlink: Bool { mode & 0xF000 == 0xA000 }
    var usesExtents: Bool { flags & Ext4Inode.EXTENTS_FL != 0 }
    var isInline: Bool { flags & Ext4Inode.INLINE_DATA_FL != 0 }
    /// The 60-byte i_block area (extent root, block map, or inline data start).
    var iBlock: ArraySlice<UInt8> { raw[40..<100] }
}

/// A directory entry as returned to callers.
struct Ext4DirEntry {
    let name: String
    let ino: UInt32
    let fileType: UInt8          // 1=reg 2=dir 3=chr 4=blk 5=fifo 6=sock 7=symlink (0 if unknown)
    var isDir: Bool { fileType == 2 }
}

// MARK: - Block device abstraction

/// Positional reader over an image file, offset by the ext4 partition's start.
/// pread/pwrite are used so concurrent access needs no shared seek cursor.
final class Ext4Device {
    private let fd: Int32
    let base: UInt64             // byte offset of the filesystem within the image
    let writable: Bool

    init(path: String, writable: Bool) throws {
        let flags = (writable ? O_RDWR : O_RDONLY) | O_CLOEXEC
        let f = open(path, flags)
        guard f >= 0 else { throw Ext4Error.open("\(path): \(String(cString: strerror(errno)))") }
        self.fd = f
        self.base = 0
        self.writable = writable
    }

    /// Re-base an existing device onto a partition offset (shares the fd owner).
    private init(fd: Int32, base: UInt64, writable: Bool) {
        self.fd = fd; self.base = base; self.writable = writable
    }

    deinit { close(fd) }

    /// The image's length, read once: every read is clamped to it.
    private lazy var length: UInt64 = imageSize()

    /// Up to `count` bytes at `offset`, never past the image's end. Offsets
    /// and counts come from the image itself (block numbers, sizes), so a
    /// read is clamped to what the file holds rather than allocating what a
    /// corrupt field asks for, or trapping on an offset past off_t.
    func read(at offset: UInt64, count: Int) throws -> [UInt8] {
        let (start, overflow) = base.addingReportingOverflow(offset)
        guard !overflow, start < length, count > 0 else { return [] }
        let count = Int(min(UInt64(count), length - start))
        var buf = [UInt8](repeating: 0, count: count)
        var got = 0
        try buf.withUnsafeMutableBytes { raw in
            let p = raw.baseAddress!
            while got < count {
                let n = pread(fd, p + got, count - got, off_t(base + offset + UInt64(got)))
                if n == 0 { break }                       // short read past EOF
                if n < 0 {
                    if errno == EINTR { continue }
                    throw Ext4Error.io(String(cString: strerror(errno)))
                }
                got += n
            }
        }
        if got < count { buf.removeLast(count - got) }
        return buf
    }

    func write(at offset: UInt64, _ bytes: [UInt8]) throws {
        guard writable else { throw Ext4Error.io("device opened read-only") }
        let (start, overflow) = base.addingReportingOverflow(offset)
        guard !overflow, start <= UInt64(Int64.max) - UInt64(bytes.count) else {
            throw Ext4Error.io("write past the image (offset \(offset))")
        }
        var put = 0
        try bytes.withUnsafeBytes { raw in
            let p = raw.baseAddress!
            while put < bytes.count {
                let n = pwrite(fd, p + put, bytes.count - put, off_t(base + offset + UInt64(put)))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw Ext4Error.io(String(cString: strerror(errno)))
                }
                put += n
            }
        }
    }

    func fsync() { LibC.fsync(fd) }

    /// Raw byte size of the underlying image file (not the partition).
    func imageSize() -> UInt64 {
        var st = stat(); if fstat(fd, &st) == 0 { return UInt64(st.st_size) }
        return 0
    }
}

// MARK: - Volume

/// An opened ext4 filesystem. Read APIs are the core; Ext4Writer extends it.
final class Ext4Volume {
    let dev: Ext4Device
    let sb: Ext4Superblock
    let partitionOffset: UInt64   // where the fs starts within the image
    private var groupInodeTable: [UInt64] = []   // per-group inode-table block

    var blockSize: Int { sb.blockSize }
    var volumeName: String { sb.volumeName }

    /// Open the image, finding the ext4 filesystem (raw or inside a partition).
    init(path: String, writable: Bool = false) throws {
        self.dev = try Ext4Device(path: path, writable: writable)
        let (off, sb) = try Ext4Volume.locateFilesystem(dev)
        self.partitionOffset = off
        self.sb = sb
        try loadGroupDescriptors()
    }

    // MARK: filesystem location (raw vs MBR/GPT partition)

    /// Try offset 0 first (raw fs), then MBR/GPT partitions, then a coarse scan.
    private static func locateFilesystem(_ dev: Ext4Device) throws -> (UInt64, Ext4Superblock) {
        func trySuperblock(at part: UInt64) -> Ext4Superblock? {
            guard let bytes = try? dev.read(at: part + 1024, count: 1024) else { return nil }
            return Ext4Superblock(bytes)
        }
        // 1. Raw filesystem at offset 0.
        if let sb = trySuperblock(at: 0) { return (0, sb) }
        // 2. Partition tables give candidate starts.
        for start in partitionStarts(dev) {
            if let sb = trySuperblock(at: start) { return (start, sb) }
        }
        // 3. Fallback: scan the first 64 MiB at 1 MiB alignment (common
        //    partition alignment) for a stray ext4 superblock.
        let imgSize = dev.imageSize()
        var off: UInt64 = 1 << 20
        while off < min(imgSize, 64 << 20) {
            if let sb = trySuperblock(at: off) { return (off, sb) }
            off += 1 << 20
        }
        throw Ext4Error.notExt4
    }

    /// Candidate partition start offsets (bytes) from an MBR and/or GPT.
    private static func partitionStarts(_ dev: Ext4Device) -> [UInt64] {
        var starts: [UInt64] = []
        guard let first = try? dev.read(at: 0, count: 512), first.count == 512 else { return starts }
        let sectorSize: UInt64 = 512
        // GPT? "EFI PART" at LBA 1.
        if let hdr = try? dev.read(at: sectorSize, count: 512), hdr.count == 512,
           Array(hdr[0..<8]) == Array("EFI PART".utf8) {
            let partEntryLBA = le64(hdr, 72)
            let numEntries = le32(hdr, 80)
            let entrySize = le32(hdr, 84)
            let count = min(numEntries, 128)
            if let table = try? dev.read(at: partEntryLBA * sectorSize,
                                         count: Int(count) * Int(entrySize)) {
                for i in 0..<Int(count) {
                    let e = i * Int(entrySize)
                    guard e + 40 <= table.count else { break }
                    // Skip empty entries (zero type GUID).
                    if Array(table[e..<e+16]).allSatisfy({ $0 == 0 }) { continue }
                    let firstLBA = le64(table, e + 32)
                    starts.append(firstLBA * sectorSize)
                }
            }
        }
        // MBR partitions (also covers the protective/hybrid case).
        if first[510] == 0x55 && first[511] == 0xAA {
            for i in 0..<4 {
                let e = 446 + i * 16
                let type = first[e + 4]
                if type == 0 { continue }               // empty
                if type == 0xEE { continue }            // GPT protective, handled above
                let lba = UInt64(le32(first, e + 8))
                if lba != 0 { starts.append(lba * sectorSize) }
            }
        }
        return starts
    }

    // MARK: group descriptors

    private func loadGroupDescriptors() throws {
        // The GDT lives in the block right after the block holding the superblock.
        let gdtBlock = UInt64(sb.firstDataBlock) + 1
        let count = sb.groupCount
        let bytes = try readBlocks(startBlock: gdtBlock,
                                   count: (count * sb.descSize + blockSize - 1) / blockSize)
        // Short when the table runs past the image's end (reads are clamped).
        guard bytes.count >= count * sb.descSize else { throw Ext4Error.io("group descriptors run past the image") }
        groupInodeTable.reserveCapacity(count)
        for g in 0..<count {
            let o = g * sb.descSize
            let lo = UInt64(le32(bytes, o + 8))
            let hi = sb.is64Bit && sb.descSize >= 64 ? UInt64(le32(bytes, o + 40)) : 0
            groupInodeTable.append(lo | (hi << 32))
        }
    }

    // MARK: block I/O
    //
    // All filesystem offsets are relative to the ext4 superblock; the partition
    // may start partway into the image (GPT disk), so every read is rebased by
    // partitionOffset here. (locateFilesystem rebases its own probe reads.)

    func fsRead(at offset: UInt64, count: Int) throws -> [UInt8] {
        try dev.read(at: partitionOffset + offset, count: count)
    }

    func fsWrite(at offset: UInt64, _ bytes: [UInt8]) throws {
        try dev.write(at: partitionOffset + offset, bytes)
    }

    func readBlock(_ block: UInt64) throws -> [UInt8] {
        let (at, overflow) = block.multipliedReportingOverflow(by: UInt64(blockSize))
        guard block < sb.blocksCount, !overflow else { throw Ext4Error.io("block \(block) is past the filesystem") }
        return try fsRead(at: at, count: blockSize)
    }

    private func readBlocks(startBlock: UInt64, count: Int) throws -> [UInt8] {
        let (bytes, overflow) = count.multipliedReportingOverflow(by: blockSize)
        let (at, overflow2) = startBlock.multipliedReportingOverflow(by: UInt64(blockSize))
        guard startBlock < sb.blocksCount, UInt64(max(count, 0)) <= sb.blocksCount - startBlock,
              !overflow, !overflow2 else { throw Ext4Error.io("blocks \(startBlock)+\(count) are past the filesystem") }
        return try fsRead(at: at, count: bytes)
    }

    // MARK: inodes

    /// Filesystem-relative byte offset of an inode's on-disk record.
    func inodeByteOffset(_ ino: UInt32) throws -> UInt64 {
        guard ino >= 1 else { throw Ext4Error.badInode(ino) }
        let group = Int((ino - 1) / sb.inodesPerGroup)
        let index = Int((ino - 1) % sb.inodesPerGroup)
        guard group < groupInodeTable.count else { throw Ext4Error.badInode(ino) }
        return groupInodeTable[group] * UInt64(blockSize) + UInt64(index * sb.inodeSize)
    }

    func inode(_ ino: UInt32) throws -> Ext4Inode {
        let byteOff = try inodeByteOffset(ino)
        let raw = try fsRead(at: byteOff, count: sb.inodeSize)
        guard raw.count >= 128 else { throw Ext4Error.badInode(ino) }
        let mode = le16(raw, 0)
        let sizeLo = UInt64(le32(raw, 4))
        // Upper 32 bits of size live in i_size_high (@108) for regular files.
        let sizeHi = UInt64(le32(raw, 108))
        let isReg = mode & 0xF000 == 0x8000
        let size = isReg ? (sizeLo | (sizeHi << 32)) : sizeLo
        return Ext4Inode(ino: ino, mode: mode, size: size,
                         flags: le32(raw, 32), links: le16(raw, 26), raw: raw)
    }

    // MARK: file contents

    /// The full byte contents of a regular file or directory inode.
    /// The filesystem's size in bytes. blocksCount is the image's word, so
    /// the product saturates rather than trapping.
    var byteSize: UInt64 {
        let (p, overflow) = sb.blocksCount.multipliedReportingOverflow(by: UInt64(blockSize))
        return overflow ? .max : p
    }

    /// The most a whole-file read holds in memory (`readData` with no limit):
    /// a resource bound, not a validity one. A sparse file's logical size can
    /// pass the filesystem's own (an 8 MiB volume holds a 16 MiB file with
    /// holes), so that's no sign of corruption; past this it's `tooLarge`.
    /// `writeData` streams, and has no such bound.
    static let maxBufferedBytes: UInt64 = 512 << 20

    /// An inode's data: its first `limit` bytes, or all of it when no limit
    /// is given. i_size is the image's word, and a guest makes a terabyte
    /// sparse file with one `truncate`, so a read never allocates more than
    /// `limit`, or without one `maxBufferedBytes`.
    func readData(_ inode: Ext4Inode, limit: Int? = nil) throws -> [UInt8] {
        if inode.isInline {
            // Inline data: first 60 bytes live in i_block; the tail (if any) is
            // in a system.data xattr, which we don't parse — cap to what we have.
            let want = Int(min(inode.size, 60, UInt64(max(limit ?? 60, 0))))
            return Array(inode.iBlock.prefix(want))
        }
        let size: UInt64
        if let limit {
            size = min(inode.size, UInt64(max(limit, 0)))
        } else {
            guard inode.size <= Self.maxBufferedBytes else { throw Ext4Error.tooLarge(inode.ino) }
            size = inode.size
        }
        var out = [UInt8](); out.reserveCapacity(Int(size))
        try forEachBlock(inode, size: size) { out.append(contentsOf: $0) }
        return out
    }

    /// Up to `count` bytes of a regular file from `offset`; holes are zeros.
    func readData(_ inode: Ext4Inode, from offset: UInt64, count: Int) throws -> [UInt8] {
        guard inode.size <= UInt64(Int.max), count > 0, offset < inode.size else { return [] }
        if inode.isInline {
            // Past the 60 bytes in the inode, it's in an attribute not read here.
            guard inode.size <= 60 else { throw Ext4Error.unsupported("inline data") }
            return Array(inode.iBlock.prefix(Int(inode.size)).dropFirst(Int(offset)).prefix(count))
        }
        let bs = blockSize, start = Int(offset)
        let end = start + min(count, Int(inode.size) - start)
        let first = start / bs, last = (end - 1) / bs + 1
        let map = try blockMap(inode, from: first, upTo: last)
        var out = [UInt8](); out.reserveCapacity((last - first) * bs)
        for lbn in first..<last {
            if let phys = map[lbn], phys != 0 {
                let block = try readBlock(phys)
                guard block.count == bs else { throw Ext4Error.io("block \(phys) is cut short") }
                out += block
            } else {
                out += [UInt8](repeating: 0, count: bs)
            }
        }
        return Array(out[(start - first * bs)..<(end - first * bs)])
    }

    /// A whole file written to `handle` (the browser's Extract): only the
    /// blocks its map has, each at its offset; its holes are left as holes,
    /// and the size set at the end. Never held in memory, and a sparse file stays sparse, whatever
    /// its logical size (which can pass the filesystem's). Returns its size.
    func writeData(_ inode: Ext4Inode, to handle: FileHandle) throws -> UInt64 {
        if inode.isInline {
            let bytes = try readData(inode)
            try handle.write(contentsOf: bytes)
            return UInt64(bytes.count)
        }
        // A logical block number is 32 bits: no file is larger (16 TiB at 4K).
        let bs = blockSize
        guard inode.size <= (UInt64(1) << 32) * UInt64(bs), inode.size <= UInt64(Int.max) else {
            throw Ext4Error.badInode(inode.ino)
        }
        let base = try handle.offset()
        let total = Int(inode.size)
        let numBlocks = (total + bs - 1) / bs
        // A file can't take more blocks than the filesystem has, data and map
        // alike: a hostile map pointing at the same blocks over and over stops
        // there, not after writing terabytes.
        var budget = sb.blocksCount
        func spend() throws {
            guard budget > 0 else { throw Ext4Error.badInode(inode.ino) }
            budget -= 1
        }
        func put(_ lbn: Int, _ phys: UInt64) throws {
            guard lbn < numBlocks, phys != 0 else { return }   // a hole stays one
            try spend()
            let block = try readBlock(phys)
            let want = min(bs, total - lbn * bs)
            try handle.seek(toOffset: base + UInt64(lbn * bs))
            try handle.write(contentsOf: want == bs ? block : Array(block.prefix(want)))
        }
        // What the file has, as its map says it: never a walk of every block
        // up to i_size, which may be a terabyte of holes.
        if inode.usesExtents {
            try walkExtentTree(Array(inode.iBlock), from: 0, limit: numBlocks, onRead: spend) { logical, len, phys in
                let lo = max(logical, 0), hi = min(logical + len, numBlocks)
                if lo < hi { for b in lo..<hi { try put(b, phys + UInt64(b - logical)) } }
            }
        } else {
            try walkLegacy(inode, limit: numBlocks, onRead: spend, put)
        }
        // The size, its trailing hole included; never shorter than the file was.
        let end = try handle.seekToEnd()
        if end < base + inode.size { try handle.truncate(atOffset: base + inode.size) }
        return inode.size
    }

    /// The first `size` bytes of a block-mapped inode, block by block (holes
    /// as zeros), the last one trimmed.
    private func forEachBlock(_ inode: Ext4Inode, size: UInt64, _ body: ([UInt8]) throws -> Void) throws {
        let bs = blockSize
        let total = Int(size)
        let numBlocks = (total + bs - 1) / bs
        let map = try blockMap(inode, upTo: numBlocks)
        for lbn in 0..<numBlocks {
            let want = min(bs, total - lbn * bs)
            if let phys = map[lbn], phys != 0 {
                let block = try readBlock(phys)
                try body(want == bs ? block : Array(block.prefix(want)))
            } else {
                try body([UInt8](repeating: 0, count: want))   // sparse hole
            }
        }
    }

    /// logical-block -> physical-block map for the first `upTo` blocks.
    /// The physical block of each mapped logical block in `from..<upTo`.
    func blockMap(_ inode: Ext4Inode, from: Int = 0, upTo: Int) throws -> [Int: UInt64] {
        if inode.usesExtents {
            var map = [Int: UInt64]()
            try walkExtents(Array(inode.iBlock), into: &map, from: from, limit: upTo)
            return map
        } else {
            return try legacyBlockMap(inode, from: from, upTo: upTo)
        }
    }

    /// Recursively walk an extent tree node (header + entries).
    /// ext4's extent trees are at most 5 levels below the inode.
    static let maxExtentDepth = 5

    private func walkExtents(_ node: [UInt8], into map: inout [Int: UInt64], from: Int = 0, limit: Int) throws {
        try walkExtentTree(node, from: from, limit: limit) { logical, len, phys in
            // Only the part inside the window, not every block it covers.
            let lo = max(logical, from), hi = min(logical + len, limit)
            if lo < hi { for b in lo..<hi { map[b] = phys + UInt64(b - logical) } }
        }
    }

    /// Each leaf extent (first logical block, length, first physical block)
    /// that may cover `from..<limit`, in tree order. `onRead` is told before
    /// each interior node is read (a budget can stop a hostile tree there).
    private func walkExtentTree(_ node: [UInt8], from: Int, limit: Int, expectedDepth: Int? = nil,
                                onRead: () throws -> Void = {},
                                _ visit: (Int, Int, UInt64) throws -> Void) throws {
        guard node.count >= 12, le16(node, 0) == 0xF30A else {
            throw Ext4Error.unsupported("bad extent header")
        }
        let entries = Int(le16(node, 2))
        let depth = Int(le16(node, 6))
        // Each level is one shallower than its parent, so an index that
        // points back up the tree (or at itself) ends here, not in a stack
        // overflow on the host.
        guard depth <= Self.maxExtentDepth, expectedDepth.map({ depth == $0 }) ?? true else {
            throw Ext4Error.unsupported("bad extent tree depth")
        }
        for i in 0..<entries {
            let e = 12 + i * 12
            guard e + 12 <= node.count else { break }
            if depth == 0 {
                // leaf: ext4_extent
                let logical = Int(le32(node, e))
                var len = Int(le16(node, e + 4))
                if len > 32768 { len -= 32768 }          // uninitialized extent
                let physHi = UInt64(le16(node, e + 6))
                let physLo = UInt64(le32(node, e + 8))
                let phys = (physHi << 32) | physLo
                try visit(logical, len, phys)
            } else {
                // internal: ext4_extent_idx -> child node block. It covers
                // its first logical block up to the next index's: one wholly
                // outside the window isn't read (each window would re-read
                // the whole tree).
                let first = Int(le32(node, e))
                if first >= limit { break }
                if i + 1 < entries, 12 + (i + 1) * 12 + 12 <= node.count,
                   Int(le32(node, 12 + (i + 1) * 12)) <= from { continue }
                let leafLo = UInt64(le32(node, e + 4))
                let leafHi = UInt64(le16(node, e + 8))
                let child = (leafHi << 32) | leafLo
                try onRead()
                let childBytes = try readBlock(child)
                try walkExtentTree(childBytes, from: from, limit: limit, expectedDepth: depth - 1,
                                   onRead: onRead, visit)
            }
        }
    }

    /// Each mapped block of a classic direct/indirect map below `limit`, in
    /// order; a hole's whole subtree is passed over in one step, not block by
    /// block. `onRead` is told before each table is read.
    private func walkLegacy(_ inode: Ext4Inode, limit: Int, onRead: () throws -> Void,
                            _ visit: (Int, UInt64) throws -> Void) throws {
        let ib = Array(inode.iBlock)
        let ptrsPerBlock = blockSize / 4
        func ptr(_ i: Int) -> UInt64 { UInt64(le32(ib, i * 4)) }
        var lbn = 0
        for i in 0..<12 {
            guard lbn < limit else { return }
            if ptr(i) != 0 { try visit(lbn, ptr(i)) }
            lbn += 1
        }
        // False once past `limit`.
        func indirect(_ blk: UInt64, level: Int) throws -> Bool {
            guard lbn < limit else { return false }
            if blk == 0 {
                lbn += Int(powInt(ptrsPerBlock, level))
                return lbn < limit
            }
            try onRead()
            let table = try readBlock(blk)
            for i in 0..<ptrsPerBlock {
                let p = UInt64(le32(table, i * 4))
                if level == 1 {
                    guard lbn < limit else { return false }
                    if p != 0 { try visit(lbn, p) }
                    lbn += 1
                } else if try !indirect(p, level: level - 1) { return false }
            }
            return true
        }
        if try !indirect(ptr(12), level: 1) { return }
        if try !indirect(ptr(13), level: 2) { return }
        _ = try indirect(ptr(14), level: 3)
    }

    /// Classic ext2/3 direct/indirect block map.
    private func legacyBlockMap(_ inode: Ext4Inode, from: Int = 0, upTo: Int) throws -> [Int: UInt64] {
        var map = [Int: UInt64]()
        let ib = Array(inode.iBlock)
        let ptrsPerBlock = blockSize / 4
        func ptr(_ i: Int) -> UInt64 { UInt64(le32(ib, i * 4)) }

        var lbn = 0
        func place(_ phys: UInt64) -> Bool {
            if lbn >= upTo { return false }
            if phys != 0, lbn >= from { map[lbn] = phys }
            lbn += 1
            return true
        }
        // 12 direct
        for i in 0..<12 { if !place(ptr(i)) { return map } }
        // single / double / triple indirect
        func indirect(_ blk: UInt64, level: Int) throws -> Bool {
            let span = Int(powInt(ptrsPerBlock, level))
            // All holes, or all before the window: skipped, not read.
            if blk == 0 || lbn + span <= from {
                if lbn + span > upTo { lbn = upTo; return false }
                lbn += span
                return true
            }
            let table = try readBlock(blk)
            for i in 0..<ptrsPerBlock {
                let p = UInt64(le32(table, i * 4))
                if level == 1 { if !place(p) { return false } }
                else { if try !indirect(p, level: level - 1) { return false } }
            }
            return true
        }
        if lbn < upTo { if try !indirect(ptr(12), level: 1) { return map } }
        if lbn < upTo { if try !indirect(ptr(13), level: 2) { return map } }
        if lbn < upTo { _ = try indirect(ptr(14), level: 3) }
        return map
    }

    // MARK: directories

    /// List a directory inode's entries (linear parse; works for htree dirs too,
    /// whose leaf blocks are ordinary dir blocks). "." and ".." are omitted.
    ///
    /// Read a block at a time, its block map a window at a time
    /// (`dirWindowBlocks`), holes skipped: what's held is the entries, never
    /// i_size's worth of bytes. A directory with many entries grows past any
    /// small cap (one of 64 MiB took a real directory for a corrupt inode,
    /// and fsck then refused to clear the error flag). One larger than the
    /// filesystem is corrupt. Past ext4's own limit without `large_dir`
    /// (2 GiB), or past `maxDirectoryEntries`, it's `tooLarge`: not read (i_size
    /// and the entries are the image's word; a hostile one mustn't have the
    /// host read and hold the whole image), and not called corrupt either.
    static let dirWindowBlocks = 16_384
    static let maxDirectoryBytes: UInt64 = 2 << 30
    static let maxDirectoryEntries = 4_000_000

    func listDir(_ ino: UInt32, maxBytes: UInt64 = maxDirectoryBytes,
                 maxEntries: Int = maxDirectoryEntries) throws -> [Ext4DirEntry] {
        let node = try inode(ino)
        guard node.isDir else { throw Ext4Error.notADirectory("inode \(ino)") }
        if node.isInline {
            return try inlineDirEntries(node)
        }
        guard node.size <= byteSize, node.size <= UInt64(Int.max) else { throw Ext4Error.badInode(ino) }
        guard node.size <= maxBytes else { throw Ext4Error.tooLarge(ino) }
        let bs = blockSize, total = Int(node.size)
        let numBlocks = (total + bs - 1) / bs
        var out = [Ext4DirEntry]()
        var from = 0
        while from < numBlocks {
            let to = min(numBlocks, from + Self.dirWindowBlocks)
            let map = try blockMap(node, from: from, upTo: to)
            for lbn in map.keys.sorted() {
                guard let phys = map[lbn], phys != 0 else { continue }   // a hole: no entries
                let block = try readBlock(phys)
                let want = min(bs, total - lbn * bs)
                out += parseDirBlock(want == bs ? block : Array(block.prefix(want)), includeDots: false)
                guard out.count <= maxEntries else { throw Ext4Error.tooLarge(ino) }
            }
            from = to
        }
        return out
    }

    /// A directory's own "." and ".." inode numbers, nil when missing. They
    /// are always the first two entries of its logical block 0, which is
    /// all that's read (never i_size's worth). An inline directory has no
    /// "." entry (it is itself) and keeps ".." in the first four bytes of
    /// its i_block area.
    func dotEntries(_ ino: UInt32) throws -> (dot: UInt32?, dotdot: UInt32?) {
        let node = try inode(ino)
        guard node.isDir else { throw Ext4Error.notADirectory("inode \(ino)") }
        if node.isInline { return (ino, le32(Array(node.iBlock), 0)) }
        guard let phys = try blockMap(node, upTo: 1)[0], phys != 0, phys < sb.blocksCount else { return (nil, nil) }
        let all = parseDirBlock(try readBlock(phys), includeDots: true)
        return (all.first { $0.name == "." }?.ino, all.first { $0.name == ".." }?.ino)
    }

    private func parseDirBlock(_ data: [UInt8], includeDots: Bool) -> [Ext4DirEntry] {
        var out = [Ext4DirEntry]()
        let bs = blockSize
        var block = 0
        while block * bs < data.count {
            var pos = block * bs
            let end = min(pos + bs, data.count)
            while pos + 8 <= end {
                let entryIno = le32(data, pos)
                let recLen = Int(le16(data, pos + 4))
                if recLen < 8 { break }                  // corrupt; stop this block
                let nameLen = Int(data[pos + 6])
                if entryIno != 0 && pos + 8 + nameLen <= end {
                    let fileType = sb.hasFiletype ? data[pos + 7] : 0
                    let name = String(decoding: data[(pos + 8)..<(pos + 8 + nameLen)], as: UTF8.self)
                    if includeDots || (name != "." && name != "..") {
                        out.append(Ext4DirEntry(name: name, ino: entryIno, fileType: fileType))
                    }
                }
                pos += recLen
            }
            block += 1
        }
        return out
    }

    private func inlineDirEntries(_ node: Ext4Inode) throws -> [Ext4DirEntry] {
        // Inline dir: first 4 bytes are the "." fake header, then a normal
        // dir-entry stream. Parse conservatively from the i_block area.
        let data = Array(node.iBlock)
        var out = [Ext4DirEntry]()
        var pos = 4                                       // skip inline "." header
        while pos + 8 <= data.count {
            let entryIno = le32(data, pos)
            let recLen = Int(le16(data, pos + 4))
            if recLen < 8 { break }
            let nameLen = Int(data[pos + 6])
            if entryIno != 0 && pos + 8 + nameLen <= data.count {
                let name = String(decoding: data[(pos + 8)..<(pos + 8 + nameLen)], as: UTF8.self)
                if name != "." && name != ".." {
                    out.append(Ext4DirEntry(name: name, ino: entryIno,
                                            fileType: sb.hasFiletype ? data[pos + 7] : 0))
                }
            }
            pos += recLen
        }
        return out
    }

    // MARK: path resolution

    static let rootInode: UInt32 = 2

    /// Resolve an absolute path (e.g. "/etc/hostname") to an inode number.
    func resolve(_ path: String) throws -> UInt32 {
        var cur = Ext4Volume.rootInode
        for comp in path.split(separator: "/") where comp != "." {
            let entries = try listDir(cur)
            guard let match = entries.first(where: { $0.name == String(comp) }) else {
                throw Ext4Error.notFound(path)
            }
            cur = match.ino
        }
        return cur
    }

    /// Read a file at an absolute path.
    func read(_ path: String) throws -> [UInt8] {
        try readData(try inode(try resolve(path)))
    }

    /// Target of a symlink inode (fast symlinks store the target inline in i_block).
    func symlinkTarget(_ node: Ext4Inode) throws -> String {
        if node.size < 60 && !node.usesExtents {
            return String(decoding: node.iBlock.prefix(Int(node.size)), as: UTF8.self)
        }
        return String(decoding: try readData(node, limit: Int(PATH_MAX)), as: UTF8.self)
    }
}

// MARK: - little-endian byte helpers

@inline(__always) func le16(_ b: [UInt8], _ o: Int) -> UInt16 {
    UInt16(b[o]) | (UInt16(b[o + 1]) << 8)
}
@inline(__always) func le32(_ b: [UInt8], _ o: Int) -> UInt32 {
    UInt32(b[o]) | (UInt32(b[o + 1]) << 8) | (UInt32(b[o + 2]) << 16) | (UInt32(b[o + 3]) << 24)
}
@inline(__always) func le64(_ b: [UInt8], _ o: Int) -> UInt64 {
    UInt64(le32(b, o)) | (UInt64(le32(b, o + 4)) << 32)
}
@inline(__always) private func powInt(_ base: Int, _ exp: Int) -> Int {
    var r = 1; for _ in 0..<exp { r *= base }; return r
}
@inline(__always) func putLE16(_ b: inout [UInt8], _ o: Int, _ v: UInt16) {
    b[o] = UInt8(v & 0xff); b[o + 1] = UInt8((v >> 8) & 0xff)
}
@inline(__always) func putLE32(_ b: inout [UInt8], _ o: Int, _ v: UInt32) {
    b[o] = UInt8(v & 0xff); b[o + 1] = UInt8((v >> 8) & 0xff)
    b[o + 2] = UInt8((v >> 16) & 0xff); b[o + 3] = UInt8((v >> 24) & 0xff)
}
