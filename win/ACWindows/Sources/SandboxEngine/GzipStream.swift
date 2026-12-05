import CZlib
import Foundation
import WinSDK

/// A gzip file decompressed as a stream, in process (zlib): the Windows
/// server's stand-in for ImageFetch's `/usr/bin/gunzip -c` pipe, which
/// Windows doesn't have. Multi-member files (pigz's) decode as one stream,
/// as with gunzip; a file that ends mid-member is an error.
// @port-skip linux-only: windows-only: gunzip without a gunzip binary
public final class GzipStream {
    private let input: FileHandle
    private var stream = z_stream()
    private var inBuffer: [UInt8] = []
    private var inOffset = 0
    private var inputDone = false
    /// The last member ended and nothing has been decoded since.
    private var atMemberEnd = false
    private var finished = false

    // @port-skip linux-only: windows-only: see GzipStream
    public init(path: String) throws {
        input = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        // 16 + 15: a gzip wrapper, the largest window.
        let r = inflateInit2_(&stream, 16 + 15, zlibVersion(), Int32(MemoryLayout<z_stream>.size))
        guard r == Z_OK else { throw ImageFetchError.expandFailed("zlib init failed (\(r))") }
    }

    deinit {
        inflateEnd(&stream)
        try? input.close()
    }

    /// Up to `count` decompressed bytes; empty at the end.
    // @port-skip linux-only: windows-only: see GzipStream
    public func read(_ count: Int) throws -> Data {
        var out = [UInt8](repeating: 0, count: count)
        var produced = 0
        while produced < count && !finished {
            if inOffset >= inBuffer.count {
                if inputDone {
                    guard atMemberEnd else { throw ImageFetchError.expandFailed("the gzip stream is truncated") }
                    finished = true
                    break
                }
                let chunk = try input.read(upToCount: 1 << 20) ?? Data()
                if chunk.isEmpty { inputDone = true; continue }
                inBuffer = [UInt8](chunk)
                inOffset = 0
            }
            let before = produced
            let r: Int32 = inBuffer.withUnsafeMutableBufferPointer { inp in
                out.withUnsafeMutableBufferPointer { o in
                    stream.next_in = inp.baseAddress! + inOffset
                    stream.avail_in = UInt32(inp.count - inOffset)
                    stream.next_out = o.baseAddress! + produced
                    stream.avail_out = UInt32(count - produced)
                    let r = inflate(&stream, Z_NO_FLUSH)
                    inOffset = inp.count - Int(stream.avail_in)
                    produced = count - Int(stream.avail_out)
                    return r
                }
            }
            switch r {
            case Z_STREAM_END:
                // A member ended; another may follow.
                atMemberEnd = true
                inflateReset(&stream)
            case Z_OK, Z_BUF_ERROR:
                if produced > before { atMemberEnd = false }
            default:
                throw ImageFetchError.expandFailed("the gzip stream is corrupt (zlib \(r))")
            }
        }
        return Data(out[0..<produced])
    }
}


extension GzipStream {
    /// Marks `path` sparse (FSCTL_SET_SPARSE): NTFS fills the ranges a
    /// writer seeks over with zeros on disk unless the file is sparse, and
    /// ImageFetch skips the image's empty chunks to keep it small.
    // @port-skip linux-only: windows-only: sparse files on NTFS
    public static func markSparse(_ path: String) {
        var w = Array(path.utf16) + [0]
        let h = CreateFileW(&w, DWORD(GENERIC_WRITE), DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE), nil,
                            DWORD(OPEN_EXISTING), DWORD(FILE_ATTRIBUTE_NORMAL), nil)
        guard let h, h != INVALID_HANDLE_VALUE else { return }
        defer { CloseHandle(h) }
        var got: DWORD = 0
        _ = DeviceIoControl(h, DWORD(0x900C4) /* FSCTL_SET_SPARSE */, nil, 0, nil, 0, &got, nil)
    }
}
