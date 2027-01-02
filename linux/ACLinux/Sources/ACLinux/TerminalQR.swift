import Foundation

/// A QR code for a terminal (macOS draws its own with Core Image: QRImage):
/// byte mode, error correction L, versions 1-20 (858 bytes), which is far
/// more than a device link needs.
// @port-skip linux-only: Core Image's QR generator, for a terminal
public enum TerminalQR {
    /// Error correction codewords per block and blocks, per version, at level L.
    private static let eccPerBlock = [7, 10, 15, 20, 26, 18, 20, 24, 30, 18, 20, 24, 26, 30, 22, 24, 28, 30, 28, 28]
    private static let blockCount = [1, 1, 1, 1, 1, 2, 2, 2, 2, 4, 4, 4, 4, 4, 6, 6, 6, 6, 7, 8]

    /// The code's modules, row by row (true: dark), without the quiet zone;
    /// nil when `text` doesn't fit.
    // @port-skip linux-only: see TerminalQR
    public static func modules(_ text: String) -> [[Bool]]? {
        let bytes = Array(text.utf8)
        guard let version = (1...20).first(where: { v in
            4 + (v < 10 ? 8 : 16) + bytes.count * 8 <= dataCodewords(v) * 8
        }) else { return nil }
        var g = Grid(version)
        g.place(interleaved(payload(bytes, version), version))
        // The mask with the lowest penalty: any reads, this one reads best.
        let masked = (0..<8).map { g.masked($0) }
        return masked.min { penalty($0) < penalty($1) }
    }

    /// The code as lines of half blocks, two rows a line, black on white
    /// whatever the terminal's colours, its 4-module quiet zone included.
    // @port-skip linux-only: see TerminalQR
    public static func lines(_ text: String) -> [String]? {
        guard let m = modules(text) else { return nil }
        let n = m.count
        func dark(_ r: Int, _ c: Int) -> Bool { r >= 0 && c >= 0 && r < n && c < n && m[r][c] }
        return stride(from: -4, to: n + 4, by: 2).map { r in
            let row = (-4..<(n + 4)).map { c -> String in
                switch (dark(r, c), dark(r + 1, c)) {
                case (true, true): return "█"
                case (true, false): return "▀"
                case (false, true): return "▄"
                case (false, false): return " "
                }
            }.joined()
            return "\u{1B}[38;5;16;48;5;231m" + row + "\u{1B}[0m"
        }
    }

    // MARK: Codewords

    // @port-skip linux-only: see TerminalQR
    private static func rawModules(_ v: Int) -> Int {
        var n = (16 * v + 128) * v + 64
        if v >= 2 {
            let a = v / 7 + 2
            n -= (25 * a - 10) * a - 55
            if v >= 7 { n -= 36 }
        }
        return n
    }

    // @port-skip linux-only: see TerminalQR
    private static func dataCodewords(_ v: Int) -> Int { rawModules(v) / 8 - eccPerBlock[v - 1] * blockCount[v - 1] }

    /// Mode, length, bytes, terminator and padding.
    // @port-skip linux-only: see TerminalQR
    private static func payload(_ bytes: [UInt8], _ v: Int) -> [UInt8] {
        var bits: [Bool] = []
        func add(_ value: Int, _ n: Int) { for i in (0..<n).reversed() { bits.append(value >> i & 1 == 1) } }
        add(0b0100, 4)
        add(bytes.count, v < 10 ? 8 : 16)
        for b in bytes { add(Int(b), 8) }
        let capacity = dataCodewords(v) * 8
        add(0, min(4, capacity - bits.count))
        add(0, (8 - bits.count % 8) % 8)
        var pad = 0xEC
        while bits.count < capacity { add(pad, 8); pad ^= 0xEC ^ 0x11 }
        return stride(from: 0, to: bits.count, by: 8).map { i in bits[i..<(i + 8)].reduce(0) { $0 << 1 | ($1 ? 1 : 0) } }
    }

    // @port-skip linux-only: see TerminalQR
    private static func gfMultiply(_ x: UInt8, _ y: UInt8) -> UInt8 {
        var z = 0
        for i in (0..<8).reversed() { z = (z << 1) ^ ((z >> 7) * 0x11D); z ^= Int(y >> i & 1) * Int(x) }
        return UInt8(z)
    }

    /// The blocks, each with its Reed-Solomon remainder, interleaved.
    // @port-skip linux-only: see TerminalQR
    private static func interleaved(_ data: [UInt8], _ v: Int) -> [UInt8] {
        let ecc = eccPerBlock[v - 1], blocks = blockCount[v - 1]
        var divisor = [UInt8](repeating: 0, count: ecc)
        divisor[ecc - 1] = 1
        var root: UInt8 = 1
        for _ in 0..<ecc {
            for j in 0..<ecc {
                divisor[j] = gfMultiply(divisor[j], root) ^ (j + 1 < ecc ? divisor[j + 1] : 0)
            }
            root = gfMultiply(root, 2)
        }
        let short = data.count / blocks, longer = data.count % blocks
        var parts: [(data: [UInt8], ecc: [UInt8])] = []
        var at = 0
        for i in 0..<blocks {
            let part = Array(data[at..<(at + short + (i >= blocks - longer ? 1 : 0))])
            at += part.count
            var rem = [UInt8](repeating: 0, count: ecc)
            for b in part {
                let f = b ^ rem.removeFirst()
                rem.append(0)
                for j in 0..<ecc { rem[j] ^= gfMultiply(divisor[j], f) }
            }
            parts.append((part, rem))
        }
        var out: [UInt8] = []
        for i in 0...short { for p in parts where i < p.data.count { out.append(p.data[i]) } }
        for i in 0..<ecc { for p in parts { out.append(p.ecc[i]) } }
        return out
    }

    // MARK: Modules

    private struct Grid {
        let version: Int
        let size: Int
        var dark: [[Bool]]
        var fixed: [[Bool]]

        // @port-skip linux-only: see TerminalQR
        init(_ version: Int) {
            self.version = version
            size = version * 4 + 17
            dark = Array(repeating: Array(repeating: false, count: size), count: size)
            fixed = dark
            for i in 0..<size { set(6, i, i % 2 == 0); set(i, 6, i % 2 == 0) }
            for (r, c) in [(3, 3), (3, size - 4), (size - 4, 3)] {
                for dr in -4...4 {
                    for dc in -4...4 where (0..<size).contains(r + dr) && (0..<size).contains(c + dc) {
                        let d = max(abs(dr), abs(dc))
                        set(r + dr, c + dc, d != 2 && d != 4)
                    }
                }
            }
            let align = alignment()
            for (i, r) in align.enumerated() {
                for (j, c) in align.enumerated() {
                    if (i == 0 && j == 0) || (i == 0 && j == align.count - 1) || (i == align.count - 1 && j == 0) { continue }
                    for dr in -2...2 { for dc in -2...2 { set(r + dr, c + dc, max(abs(dr), abs(dc)) != 1) } }
                }
            }
            format(0)      // reserves its place; drawn for real once masked
            if version >= 7 {
                var rem = version
                for _ in 0..<12 { rem = rem << 1 ^ (rem >> 11) * 0x1F25 }
                let bits = version << 12 | rem
                for i in 0..<18 {
                    let on = bits >> i & 1 == 1, a = size - 11 + i % 3, b = i / 3
                    set(a, b, on); set(b, a, on)
                }
            }
        }

        // @port-skip linux-only: see TerminalQR
        mutating func set(_ r: Int, _ c: Int, _ on: Bool) { dark[r][c] = on; fixed[r][c] = true }

        // @port-skip linux-only: see TerminalQR
        func alignment() -> [Int] {
            guard version > 1 else { return [] }
            let n = version / 7 + 2
            let step = (version * 8 + n * 3 + 5) / (n * 4 - 4) * 2
            return [6] + (0..<(n - 1)).map { size - 7 - $0 * step }.reversed()
        }

        /// The format bits (level L and the mask), both copies, and the dark module.
        // @port-skip linux-only: see TerminalQR
        mutating func format(_ mask: Int) {
            let data = 0b01 << 3 | mask
            var rem = data
            for _ in 0..<10 { rem = rem << 1 ^ (rem >> 9) * 0x537 }
            let bits = (data << 10 | rem) ^ 0x5412
            func bit(_ i: Int) -> Bool { bits >> i & 1 == 1 }
            for i in 0...5 { set(i, 8, bit(i)) }
            set(7, 8, bit(6)); set(8, 8, bit(7)); set(8, 7, bit(8))
            for i in 9..<15 { set(8, 14 - i, bit(i)) }
            for i in 0..<8 { set(8, size - 1 - i, bit(i)) }
            for i in 8..<15 { set(size - 15 + i, 8, bit(i)) }
            set(size - 8, 8, true)
        }

        /// The codewords, in two-module columns from the right, up then down.
        // @port-skip linux-only: see TerminalQR
        mutating func place(_ words: [UInt8]) {
            var i = 0
            var right = size - 1
            while right >= 1 {
                if right == 6 { right = 5 }
                for k in 0..<size {
                    for c in [right, right - 1] {
                        let r = (right + 1) & 2 == 0 ? size - 1 - k : k
                        if !fixed[r][c], i < words.count * 8 {
                            dark[r][c] = words[i >> 3] >> (7 - i & 7) & 1 == 1
                            i += 1
                        }
                    }
                }
                right -= 2
            }
        }

        // @port-skip linux-only: see TerminalQR
        func masked(_ mask: Int) -> [[Bool]] {
            var g = self
            for r in 0..<size {
                for c in 0..<size where !fixed[r][c] {
                    let flip: Bool
                    switch mask {
                    case 0: flip = (r + c) % 2 == 0
                    case 1: flip = r % 2 == 0
                    case 2: flip = c % 3 == 0
                    case 3: flip = (r + c) % 3 == 0
                    case 4: flip = (r / 2 + c / 3) % 2 == 0
                    case 5: flip = r * c % 2 + r * c % 3 == 0
                    case 6: flip = (r * c % 2 + r * c % 3) % 2 == 0
                    default: flip = ((r + c) % 2 + r * c % 3) % 2 == 0
                    }
                    if flip { g.dark[r][c].toggle() }
                }
            }
            g.format(mask)
            return g.dark
        }
    }

    /// The standard's penalty: long runs, 2x2 blocks, finder look-alikes and
    /// an uneven share of dark modules.
    // @port-skip linux-only: see TerminalQR
    private static func penalty(_ m: [[Bool]]) -> Int {
        let n = m.count
        var score = 0
        let finder = [true, false, true, true, true, false, true]
        let light = [false, false, false, false]
        let columns = (0..<n).map { c in m.map { $0[c] } }
        for line in m + columns {
            var run = 1
            for i in 1...n {
                if i < n, line[i] == line[i - 1] { run += 1; continue }
                if run >= 5 { score += run - 2 }
                run = 1
            }
            for i in 0...(n - 11) {
                let w = Array(line[i..<(i + 11)])
                if w == finder + light || w == light + finder { score += 40 }
            }
        }
        for r in 0..<(n - 1) {
            for c in 0..<(n - 1) where m[r][c] == m[r][c + 1] && m[r][c] == m[r + 1][c] && m[r][c] == m[r + 1][c + 1] { score += 3 }
        }
        let on = m.reduce(0) { $0 + $1.filter { $0 }.count }
        return score + abs(on * 20 - n * n * 10) / (n * n) * 10
    }
}
