import CWinPlatform
import Foundation
import WinSDK

/// Writes dynamic VHDX files (MS-VHDX) from raw disk images.
///
/// Why: Linux keeps a workspace's disks as raw sparse files (`disk.raw`,
/// `home.img`, `data.img`) that the shared code builds and edits on the
/// host (the ext4 home seed, the machine-id). Hyper-V attaches only VHD/VHDX,
/// never a sparse file (0xC03A001A), and virtdisk refuses a sparse file as a
/// conversion source too; a fully allocated copy of a 20 GiB home is out of
/// the question. So the raw image is converted here: only its allocated
/// ranges are read, and only blocks with data are written.
///
/// Layout (MS-VHDX 2.0): file identifier, two headers (64 KiB, 128 KiB), two
/// region tables (192 KiB, 256 KiB), an empty log (1 MiB), the metadata region
/// (2 MiB), the BAT (3 MiB), then payload blocks, 1 MiB aligned.
// @port-skip linux-only: windows-only: Hyper-V's disk format (Linux attaches the raw files)
public enum Vhdx {
    public static let defaultBlockSize: UInt32 = 2 << 20
    static let logicalSector: UInt32 = 512
    static let physicalSector: UInt32 = 4096
    static let mib: UInt64 = 1 << 20

    static let batRegion = guid("2DC27766-F623-4200-9D64-115E9BFD4A08")
    static let metadataRegion = guid("8B7CA206-4790-4B9A-B8FE-575F050F886E")
    static let fileParameters = guid("CAA16737-FA36-4D43-B3B6-33F0AA44E76B")
    static let virtualDiskSize = guid("2FA54224-CD1B-4876-B211-5DBED83BF4B8")
    static let virtualDiskID = guid("BECA12AB-B2E6-4523-93EF-C309E000C746")
    static let logicalSectorSize = guid("8141BF1D-A96F-4709-BA47-F233A8FAAB5F")
    static let physicalSectorSize = guid("CDA348C7-445D-4471-9CC9-E9885251C556")

    /// Converts the raw image at `raw` into a new dynamic VHDX at `vhdx`
    /// (replaced if it exists; written to a temporary name, then renamed).
    /// `virtualSize` defaults to the raw file's size, rounded up to 1 MiB.
    // @port-skip linux-only: windows-only: raw -> VHDX
    public static func convert(raw: String, to vhdx: String, virtualSize: UInt64? = nil,
                               blockSize: UInt32 = defaultBlockSize) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: raw)
        let rawSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let size = roundUp(virtualSize ?? rawSize, mib)
        guard size >= rawSize else { throw MachineError.invalidConfig("VHDX size \(size) under the image's \(rawSize)") }
        let tmp = vhdx + ".tmp"
        try? FileManager.default.removeItem(atPath: tmp)
        guard FileManager.default.createFile(atPath: tmp, contents: nil) else { throw MachineError.io("create \(tmp)", EACCES) }
        let out = try FileHandle(forWritingTo: URL(fileURLWithPath: tmp))
        let input = try FileHandle(forReadingFrom: URL(fileURLWithPath: raw))
        do {
            try write(input: input, inputSize: rawSize, ranges: allocatedRanges(raw, size: rawSize),
                      out: out, virtualSize: size, blockSize: blockSize)
            try out.synchronize()
            try out.close()
            try input.close()
        } catch {
            try? out.close()
            try? input.close()
            try? FileManager.default.removeItem(atPath: tmp)
            throw error
        }
        try? FileManager.default.removeItem(atPath: vhdx)
        try FileManager.default.moveItem(atPath: tmp, toPath: vhdx)
    }

    /// Creates an empty dynamic VHDX of `virtualSize` bytes.
    // @port-skip linux-only: windows-only: an empty VHDX
    public static func create(_ path: String, virtualSize: UInt64, blockSize: UInt32 = defaultBlockSize) throws {
        try? FileManager.default.removeItem(atPath: path)
        guard FileManager.default.createFile(atPath: path, contents: nil) else { throw MachineError.io("create \(path)", EACCES) }
        let out = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? out.close() }
        try write(input: nil, inputSize: 0, ranges: [], out: out, virtualSize: roundUp(virtualSize, mib), blockSize: blockSize)
    }

    // @port-skip linux-only: windows-only: VHDX layout
    static func write(input: FileHandle?, inputSize: UInt64, ranges: [Range<UInt64>], out: FileHandle,
                      virtualSize: UInt64, blockSize: UInt32) throws {
        let bs = UInt64(blockSize)
        let payloadBlocks = (virtualSize + bs - 1) / bs
        let chunkRatio = (UInt64(1) << 23) * UInt64(logicalSector) / bs
        let batEntries = payloadBlocks + (payloadBlocks == 0 ? 0 : (payloadBlocks - 1) / chunkRatio)
        let batOffset: UInt64 = 3 * mib
        let batLength = roundUp(batEntries * 8, mib)
        var bat = [UInt64](repeating: 0, count: Int(batEntries))
        var next = batOffset + batLength

        // Payload: every block that the allocated ranges touch and that
        // isn't all zeros.
        var blocks = Set<UInt64>()
        for r in ranges where r.lowerBound < inputSize {
            var b = r.lowerBound / bs
            while b * bs < min(r.upperBound, inputSize) { blocks.insert(b); b += 1 }
        }
        var buffer = Data(count: Int(bs))
        if let input {
            for b in blocks.sorted() {
                try input.seek(toOffset: b * bs)
                let want = Int(min(bs, inputSize - b * bs))
                var data = try input.read(upToCount: want) ?? Data()
                if data.allSatisfy({ $0 == 0 }) { continue }
                if data.count < Int(bs) { data.append(Data(count: Int(bs) - data.count)) }
                try out.seek(toOffset: next)
                try out.write(contentsOf: data)
                let index = Int(b + b / chunkRatio)
                bat[index] = (next / mib) << 20 | 6 // PAYLOAD_BLOCK_FULLY_PRESENT
                next += bs
            }
        }
        _ = buffer.count
        buffer = Data()

        // The BAT.
        var batData = Data(capacity: Int(batLength))
        for e in bat { batData.append(le64(e)) }
        batData.append(Data(count: Int(batLength) - batData.count))
        try out.seek(toOffset: batOffset)
        try out.write(contentsOf: batData)

        // Metadata.
        try out.seek(toOffset: 2 * mib)
        try out.write(contentsOf: metadata(virtualSize: virtualSize, blockSize: blockSize))

        // The log stays empty (LogGuid zero): 1 MiB of zeros at 1 MiB.
        try out.seek(toOffset: mib)
        try out.write(contentsOf: Data(count: Int(mib)))

        // Region tables, headers, file identifier.
        let regions = regionTable(batOffset: batOffset, batLength: batLength)
        try out.seek(toOffset: 192 * 1024)
        try out.write(contentsOf: regions)
        try out.seek(toOffset: 256 * 1024)
        try out.write(contentsOf: regions)
        let fileWrite = newGUID(), dataWrite = newGUID()
        try out.seek(toOffset: 64 * 1024)
        try out.write(contentsOf: header(sequence: 1, fileWrite: fileWrite, dataWrite: dataWrite))
        try out.seek(toOffset: 128 * 1024)
        try out.write(contentsOf: header(sequence: 2, fileWrite: fileWrite, dataWrite: dataWrite))
        var ident = Data("vhdxfile".utf8)
        for u in "Bromure".utf16 { ident.append(le16(u)) }
        ident.append(Data(count: 64 * 1024 - ident.count))
        try out.seek(toOffset: 0)
        try out.write(contentsOf: ident)
        // The file ends after the last payload block (at least the BAT's end).
        try out.truncate(atOffset: max(next, batOffset + batLength))
    }

    // @port-skip linux-only: windows-only: VHDX header
    static func header(sequence: UInt64, fileWrite: Data, dataWrite: Data) -> Data {
        var h = Data("head".utf8)
        h.append(le32(0)) // checksum, filled below
        h.append(le64(sequence))
        h.append(fileWrite)
        h.append(dataWrite)
        h.append(Data(count: 16)) // LogGuid: none
        h.append(le16(0)) // LogVersion
        h.append(le16(1)) // Version
        h.append(le32(UInt32(mib))) // LogLength
        h.append(le64(mib)) // LogOffset
        h.append(Data(count: 4096 - h.count))
        let crc = crc32c(h)
        h.replaceSubrange(4..<8, with: le32(crc))
        return h + Data(count: 64 * 1024 - 4096)
    }

    // @port-skip linux-only: windows-only: VHDX region table
    static func regionTable(batOffset: UInt64, batLength: UInt64) -> Data {
        var t = Data("regi".utf8)
        t.append(le32(0))
        t.append(le32(2))
        t.append(le32(0))
        for (id, off, len) in [(batRegion, batOffset, batLength), (metadataRegion, 2 * mib, mib)] {
            t.append(id)
            t.append(le64(off))
            t.append(le32(UInt32(len)))
            t.append(le32(1)) // Required
        }
        t.append(Data(count: 64 * 1024 - t.count))
        t.replaceSubrange(4..<8, with: le32(crc32c(t)))
        return t
    }

    // @port-skip linux-only: windows-only: VHDX metadata
    static func metadata(virtualSize: UInt64, blockSize: UInt32) -> Data {
        // (id, payload, flags: 2 = IsVirtualDisk, 4 = IsRequired)
        let items: [(Data, Data, UInt32)] = [
            (fileParameters, le32(blockSize) + le32(0), 4),
            (virtualDiskSize, le64(virtualSize), 2 | 4),
            (virtualDiskID, newGUID(), 2 | 4),
            (logicalSectorSize, le32(logicalSector), 2 | 4),
            (physicalSectorSize, le32(physicalSector), 2 | 4),
        ]
        var region = Data("metadata".utf8)
        region.append(le16(0))
        region.append(le16(UInt16(items.count)))
        region.append(Data(count: 20))
        var payload = Data()
        let payloadStart: UInt32 = 64 * 1024
        for (id, value, flags) in items {
            region.append(id)
            region.append(le32(payloadStart + UInt32(payload.count)))
            region.append(le32(UInt32(value.count)))
            region.append(le32(flags))
            region.append(le32(0))
            payload.append(value)
            // 8-byte alignment between items.
            if payload.count % 8 != 0 { payload.append(Data(count: 8 - payload.count % 8)) }
        }
        region.append(Data(count: Int(payloadStart) - region.count))
        region.append(payload)
        region.append(Data(count: Int(mib) - region.count))
        return region
    }

    /// The file's allocated ranges (FSCTL_QUERY_ALLOCATED_RANGES); the whole
    /// file when the query isn't possible (not sparse: all allocated).
    // @port-skip linux-only: windows-only: sparse ranges
    static func allocatedRanges(_ path: String, size: UInt64) -> [Range<UInt64>] {
        guard size > 0 else { return [] }
        var w = Array(path.utf16) + [0]
        let h = CreateFileW(&w, DWORD(GENERIC_READ), DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE),
                            nil, DWORD(OPEN_EXISTING), DWORD(FILE_ATTRIBUTE_NORMAL), nil)
        guard let h, h != INVALID_HANDLE_VALUE else { return [0..<size] }
        defer { CloseHandle(h) }
        var query = FILE_ALLOCATED_RANGE_BUFFER()
        query.FileOffset.QuadPart = 0
        query.Length.QuadPart = LONGLONG(size)
        var out: [Range<UInt64>] = []
        var buf = [FILE_ALLOCATED_RANGE_BUFFER](repeating: FILE_ALLOCATED_RANGE_BUFFER(), count: 512)
        while true {
            var got: DWORD = 0
            let ok = DeviceIoControl(h, DWORD(0x940CF) /* FSCTL_QUERY_ALLOCATED_RANGES */, &query,
                                     DWORD(MemoryLayout<FILE_ALLOCATED_RANGE_BUFFER>.size), &buf,
                                     DWORD(MemoryLayout<FILE_ALLOCATED_RANGE_BUFFER>.stride * buf.count), &got, nil)
            let more = !ok && GetLastError() == ERROR_MORE_DATA
            guard ok || more else { return [0..<size] }
            let n = Int(got) / MemoryLayout<FILE_ALLOCATED_RANGE_BUFFER>.stride
            for i in 0..<n {
                let start = UInt64(buf[i].FileOffset.QuadPart)
                out.append(start..<start + UInt64(buf[i].Length.QuadPart))
            }
            guard more, let last = out.last else { break }
            query.FileOffset.QuadPart = LONGLONG(last.upperBound)
            query.Length.QuadPart = LONGLONG(size) - LONGLONG(last.upperBound)
            if query.Length.QuadPart <= 0 { break }
        }
        return out
    }

    // MARK: Encoding

    static func roundUp(_ v: UInt64, _ to: UInt64) -> UInt64 { (v + to - 1) / to * to }
    static func le16(_ v: UInt16) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    static func le32(_ v: UInt32) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
    static func le64(_ v: UInt64) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }

    /// A GUID in its on-disk (Windows, mixed-endian) byte order.
    static func guid(_ s: String) -> Data {
        var g = GUID()
        _ = bromure_guid_parse(s, &g)
        return withUnsafeBytes(of: g) { Data($0) }
    }

    static func newGUID() -> Data {
        var g = GUID()
        _ = CoCreateGuid(&g)
        return withUnsafeBytes(of: g) { Data($0) }
    }

    private static let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = c & 1 != 0 ? (c >> 1) ^ 0x82F6_3B78 : c >> 1 }
        return c
    }

    /// CRC-32C (Castagnoli), as VHDX's checksums.
    static func crc32c(_ d: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in d { c = crcTable[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }
}

// MARK: Reading back

extension Vhdx {
    struct ReadError: Error, CustomStringConvertible {
        let description: String
    }

    /// A dynamic (parentless) VHDX's virtual disk as a sparse raw file at
    /// `raw` (replaced): its present blocks written, every other block left
    /// a hole, and all-zero blocks too. The disk must have been closed
    /// cleanly (an empty log: Hyper-V flushes it when it lets the disk go).
    // @port-skip linux-only: windows-only: VHDX back to the raw images the daemon reads
    public static func extract(_ vhdx: String, toRaw raw: String) throws {
        let fd = open(vhdx, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw MachineError.io("open \(vhdx)", errno) }
        defer { close(fd) }
        func read(_ offset: UInt64, _ count: Int) throws -> [UInt8] {
            var b = [UInt8](repeating: 0, count: count)
            var got = 0
            while got < count {
                let n = b.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + got, count - got, off_t(offset) + off_t(got)) }
                guard n > 0 else { throw ReadError(description: "\(vhdx): short read at \(offset)") }
                got += n
            }
            return b
        }
        func u16(_ b: [UInt8], _ at: Int) -> UInt16 { UInt16(b[at]) | UInt16(b[at + 1]) << 8 }
        func u32(_ b: [UInt8], _ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(b[at + $1]) << (8 * UInt32($1)) } }
        func u64(_ b: [UInt8], _ at: Int) -> UInt64 { (0..<8).reduce(0) { $0 | UInt64(b[at + $1]) << (8 * UInt64($1)) } }

        guard Array(try read(0, 8)) == Array("vhdxfile".utf8) else { throw ReadError(description: "\(vhdx): not a VHDX") }
        // The current header: the valid one with the higher sequence number.
        var current: [UInt8]? = nil
        for at in [UInt64(64 << 10), UInt64(128 << 10)] {
            let h = try read(at, 4096)
            guard Array(h[0..<4]) == Array("head".utf8) else { continue }
            var zeroed = h
            for i in 4..<8 { zeroed[i] = 0 }
            guard crc32c(Data(zeroed)) == u32(h, 4) else { continue }
            if current.map({ u64(h, 8) > u64($0, 8) }) ?? true { current = h }
        }
        guard let header = current else { throw ReadError(description: "\(vhdx): no valid header") }
        guard header[48..<64].allSatisfy({ $0 == 0 }) else {
            throw ReadError(description: "\(vhdx): its log isn't empty (not closed cleanly)")
        }
        // The region table: the BAT's and the metadata's places.
        let rt = try read(192 << 10, 64 << 10)
        guard Array(rt[0..<4]) == Array("regi".utf8) else { throw ReadError(description: "\(vhdx): no region table") }
        var batAt: UInt64 = 0, metaAt: UInt64 = 0
        for i in 0..<Int(u32(rt, 8)) {
            let e = 16 + i * 32
            let id = Data(rt[e..<e + 16])
            if id == batRegion { batAt = u64(rt, e + 16) }
            if id == metadataRegion { metaAt = u64(rt, e + 16) }
        }
        guard batAt != 0, metaAt != 0 else { throw ReadError(description: "\(vhdx): no BAT or metadata region") }
        let meta = try read(metaAt, 64 << 10)
        guard Array(meta[0..<8]) == Array("metadata".utf8) else { throw ReadError(description: "\(vhdx): no metadata table") }
        var blockSize: UInt64 = 0, virtualSize: UInt64 = 0, sector: UInt64 = 512, hasParent = false
        for i in 0..<Int(u16(meta, 10)) {
            let e = 32 + i * 32
            let id = Data(meta[e..<e + 16])
            let item = try read(metaAt + UInt64(u32(meta, e + 16)), Int(max(u32(meta, e + 20), 8)))
            if id == fileParameters { blockSize = UInt64(u32(item, 0)); hasParent = u32(item, 4) & 2 != 0 }
            if id == virtualDiskSize { virtualSize = u64(item, 0) }
            if id == logicalSectorSize { sector = UInt64(u32(item, 0)) }
        }
        guard !hasParent else { throw ReadError(description: "\(vhdx): a differencing disk (only a parentless one reads back)") }
        guard blockSize > 0, virtualSize > 0 else { throw ReadError(description: "\(vhdx): no block or disk size") }
        let chunkRatio = (UInt64(1) << 23) * sector / blockSize
        let blocks = (virtualSize + blockSize - 1) / blockSize
        let batEntries = blocks + (blocks == 0 ? 0 : (blocks - 1) / chunkRatio)
        let bat = try read(batAt, Int(batEntries * 8))

        try? FileManager.default.removeItem(atPath: raw)
        let out = open(raw, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
        guard out >= 0 else { throw MachineError.io("create \(raw)", errno) }
        defer { close(out) }
        // Growing it sparse first (the POSIX layer's ftruncate): holes stay holes.
        guard ftruncate(out, off_t(virtualSize)) == 0 else { throw MachineError.io("size \(raw)", errno) }
        for b in 0..<blocks {
            let entry = u64(bat, Int((b + b / chunkRatio) * 8))
            // PAYLOAD_BLOCK_FULLY_PRESENT; every other state reads as zeros.
            guard entry & 7 == 6 else { continue }
            let length = Int(min(blockSize, virtualSize - b * blockSize))
            let data = try read((entry >> 20) << 20, length)
            if data.allSatisfy({ $0 == 0 }) { continue }
            var put = 0
            while put < length {
                let n = data.withUnsafeBytes { pwrite(out, $0.baseAddress! + put, length - put, off_t(b * blockSize) + off_t(put)) }
                guard n > 0 else { throw MachineError.io("write \(raw)", errno) }
                put += n
            }
        }
    }
}
