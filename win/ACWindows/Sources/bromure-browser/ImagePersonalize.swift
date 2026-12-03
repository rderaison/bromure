import ACWindows
import Foundation
import FoundationNetworking
import SandboxEngine

/// What the published image can't carry, added on this PC (macOS's
/// "Personalize" stage: the catalog's postinstall steps): Google Chrome and
/// Cloudflare WARP, which aren't free software, so each PC fetches them from
/// their makers. A copy of the image boots once, alone (no network, no
/// devices): `systemd.run=` runs the step from a small second disk that
/// holds it and the packages, then powers off. The copy replaces the image
/// only once the step said it worked.
enum ImagePersonalize {
    static let warpVersion = "2026.9.3927.0"
    /// Bumped when what's installed here changes: done again on every PC.
    private static let revision = 1

    private struct Package {
        var name: String
        var url: String
        var sha256: String
        var bytes: Int64
    }

    /// Pinned, as in macOS's catalog.
    private static let warp = Package(
        name: "Cloudflare WARP",
        url: "https://pkg.cloudflareclient.com/pool/noble/main/c/cloudflare-warp/cloudflare-warp_\(warpVersion)_amd64.deb",
        sha256: "1bd1dbd30b5b59ba17dd512340ee4a249d4ea370491efb1b225dab43b130ff63", bytes: 76_966_792)

    /// Chrome's current stable (Google keeps no older ones to pin, and an
    /// old browser is worse): its checksum from Google's own package list,
    /// over TLS.
    private static func chrome() async throws -> Package {
        let base = "https://dl.google.com/linux/chrome/deb/"
        guard let list = URL(string: base + "dists/stable/main/binary-amd64/Packages") else { throw ValidationErrorText("bad Chrome address") }
        let (data, resp) = try await URLSession.shared.data(from: list)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw ValidationErrorText("Google's package list couldn't be read") }
        for entry in String(decoding: data, as: UTF8.self).components(separatedBy: "\n\n") {
            var f: [String: String] = [:]
            for line in entry.split(separator: "\n") where !line.hasPrefix(" ") {
                if let c = line.firstIndex(of: ":") {
                    f[String(line[..<c])] = line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)
                }
            }
            guard f["Package"] == "google-chrome-stable", let file = f["Filename"], let sha = f["SHA256"],
                  let size = f["Size"].flatMap({ Int64($0) }) else { continue }
            // They go into a script: only what a path, a hash and a size are.
            guard file.range(of: #"^pool/[A-Za-z0-9._+/-]+\.deb$"#, options: .regularExpression) != nil,
                  sha.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil,
                  size > 1 << 20, size < 1 << 30 else { break }
            return Package(name: "Google Chrome", url: base + file, sha256: sha, bytes: size)
        }
        throw ValidationErrorText("Google's package list has no Chrome")
    }

    /// The step's disk, in blocks of this: the script, then each package.
    private static let block = 8192
    private static func blocks(_ n: Int64) -> Int64 { (n + Int64(block) - 1) / Int64(block) }

    /// WARP is extracted rather than installed (its dependencies are its
    /// tray app's; the image has its programs' libraries); Chrome is
    /// installed (Chromium brought the same dependencies), without its apt
    /// repository. As macOS's catalog steps.
    private static func script(_ warp: Package, _ chrome: Package) -> String {
        """
        #BROMURE-PERSONALIZE
        set -e
        export PATH=/usr/sbin:/usr/bin:/sbin:/bin DEBIAN_FRONTEND=noninteractive LANG=C LC_ALL=C HOME=/root
        dev="$1"
        cd /var/tmp
        unpack() {
            dd if="$dev" of="$1" bs=\(block) skip="$2" count="$3" 2>/dev/null
            truncate -s "$4" "$1"
            echo "$5  $1" | sha256sum -c -
        }
        unpack warp.deb 1 \(blocks(warp.bytes)) \(warp.bytes) \(warp.sha256)
        dpkg-deb --fsys-tarfile warp.deb | tar -x -C / --keep-directory-symlink
        rm -f warp.deb
        mkdir -p /var/lib/cloudflare-warp /var/log/cloudflare-warp
        systemctl disable warp-svc.service >/dev/null 2>&1 || true
        if ldd /bin/warp-svc | grep 'not found'; then exit 1; fi
        if ldd /usr/bin/warp-cli | grep 'not found'; then exit 1; fi
        timeout 10 /usr/bin/warp-cli --version
        unpack chrome.deb \(1 + blocks(warp.bytes)) \(blocks(chrome.bytes)) \(chrome.bytes) \(chrome.sha256)
        printf 'repo_add_once="false"\\nrepo_reenable_on_distupgrade="false"\\n' > /etc/default/google-chrome
        dpkg -i chrome.deb
        rm -f chrome.deb /etc/cron.daily/google-chrome
        test -e /etc/opt/chrome/policies/managed/bromure.json
        timeout 20 /usr/bin/google-chrome-stable --version
        sync
        echo BROMURE_PERSONALIZE_DONE > /dev/ttyS0

        """
    }
    private static let doneMarker = "BROMURE_PERSONALIZE_DONE"

    /// What the image at `dir` was personalized with; for this image only.
    private static func want(_ dir: String) -> String {
        let uuid = (try? String(contentsOfFile: dir + "/image-uuid", encoding: .utf8)) ?? "local"
        return "\(revision) warp \(warpVersion) image \(uuid.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    static func done(_ dir: String) -> Bool {
        (try? String(contentsOfFile: dir + "/personalized", encoding: .utf8)) == want(dir)
    }

    /// `progress`: a fraction of this stage, and what it's doing.
    static func run(_ dir: String, progress: @escaping @Sendable (Double, String) -> Void) async throws {
        let fm = FileManager.default
        let work = dir + ".personalize"
        try? fm.removeItem(atPath: work)
        try fm.createDirectory(atPath: work + "/run", withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: work) }

        progress(0, "Downloading Google Chrome and Cloudflare WARP…")
        let packages = [warp, try await chrome()]
        let total = Double(packages.reduce(0) { $0 + $1.bytes })
        var before = 0.0
        for (i, p) in packages.enumerated() {
            guard let url = URL(string: p.url) else { throw ValidationErrorText("bad address for \(p.name)") }
            let file = URL(fileURLWithPath: work + "/\(i).deb")
            let base = before
            try await ImageFetch.download(from: url, to: file) { got, _ in
                progress(0.6 * (base + Double(got)) / total, "Downloading \(p.name)…")
            }
            let sha = try await Task.detached { try ImageFetch.sha256Streaming(of: file) }.value
            guard sha == p.sha256 else { throw ValidationErrorText("\(p.name)'s checksum doesn't match (\(sha))") }
            before += Double(p.bytes)
        }

        progress(0.6, "Preparing the browser image…")
        let text = script(packages[0], packages[1]).replacingOccurrences(of: "\r\n", with: "\n")
        try await Task.detached {
            var disk = Data(text.utf8)
            guard disk.count <= block else { throw ValidationErrorText("the personalize step is too long") }
            disk.append(Data(repeating: 0x0A, count: block - disk.count))
            for i in packages.indices {
                let file = URL(fileURLWithPath: work + "/\(i).deb")
                disk.append(try Data(contentsOf: file))
                disk.append(Data(count: (block - disk.count % block) % block))
                try FileManager.default.removeItem(at: file)
            }
            let mib = 1 << 20
            disk.append(Data(count: (mib - disk.count % mib) % mib))
            try disk.write(to: URL(fileURLWithPath: work + "/step.img"))
            try FileManager.default.copyItem(atPath: dir + "/base.vhdx", toPath: work + "/base.vhdx")
        }.value

        progress(0.7, "Installing Google Chrome and Cloudflare WARP…")
        // The disks' order isn't fixed: whichever starts with the script.
        // ($$: systemd's own escape, $ for sh.)
        let command = "/bin/sh -c 'for d in /dev/sda /dev/sdb; do head -c \(block) $$d > /run/step; "
            + "if head -n 1 /run/step | grep -q BROMURE-PERSONALIZE; then sh /run/step $$d > /dev/ttyS0 2>&1; fi; done'"
        var c = MachineConfig(
            name: "bromure-personalize", kernel: dir + "/vmlinuz", initrd: dir + "/initrd.img",
            cmdline: "console=ttyS0 root=LABEL=root rootfstype=ext4 rw net.ifnames=0 systemd.run=\"\(command)\" "
                + "systemd.run_success_action=poweroff systemd.run_failure_action=poweroff",
            baseImage: work + "/base.vhdx", overlay: "", vsockCID: 3, runDirectory: work + "/run")
        c.writeBaseInPlace = true
        c.cpus = 2
        c.memoryMiB = 2048
        c.extraDisks = [.init(path: work + "/step.img")]
        c.serialLog = work + "/console.log"
        let vm = HcsMachine(config: c)
        await vm.setInitrdAdapter { try BrowserBootAdapter.initrd(original: $0, dest: $1) }
        try await vm.start()
        let stopped = await withTaskGroup(of: Bool.self) { g in
            g.addTask { _ = await vm.waitUntilStopped(); return true }
            g.addTask {
                try? await Task.sleep(for: .seconds(240))
                if !Task.isCancelled { _ = await vm.kill() }
                return false
            }
            let first = await g.next() ?? false
            g.cancelAll()
            return first
        }
        // The console's last bytes may land after the VM's end.
        var console = ""
        for _ in 0..<10 {
            console = (try? Data(contentsOf: URL(fileURLWithPath: work + "/console.log")))
                .map { String(decoding: $0, as: UTF8.self) } ?? ""
            if console.contains(doneMarker) { break }
            try? await Task.sleep(for: .milliseconds(300))
        }
        guard stopped, console.contains(doneMarker) else {
            throw ValidationErrorText((stopped ? "Google Chrome and Cloudflare WARP couldn't be added to the image"
                                               : "adding Google Chrome and Cloudflare WARP to the image took too long")
                + ":\n" + console.split(separator: "\n").suffix(12).joined(separator: "\n"))
        }

        progress(0.97, "Finishing…")
        Hcs.revokeAccess(vmID: vm.systemID, path: work + "/base.vhdx")
        let previous = dir + "/base.previous.vhdx"
        try? fm.removeItem(atPath: previous)
        try fm.moveItem(atPath: dir + "/base.vhdx", toPath: previous)
        do {
            try fm.moveItem(atPath: work + "/base.vhdx", toPath: dir + "/base.vhdx")
        } catch {
            try? fm.moveItem(atPath: previous, toPath: dir + "/base.vhdx")
            throw error
        }
        try? fm.removeItem(atPath: previous)
        try want(dir).write(toFile: dir + "/personalized", atomically: true, encoding: .utf8)
        progress(1, "Done.")
    }
}
