"""scripts/update-warp-pin.py: picks Cloudflare's newest WARP and repins
the catalog step to it. Offline: a sample index and the real catalog."""

import importlib.util
import json
import os
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
spec = importlib.util.spec_from_file_location("update_warp_pin", os.path.join(ROOT, "scripts", "update-warp-pin.py"))
pin = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pin)

CATALOG = os.path.join(ROOT, pin.DEFAULT_CATALOG)
SHA_A = "a" * 64
SHA_B = "b" * 64


def stanza(package, version, sha, filename=None):
    filename = filename or f"pool/bookworm/main/c/{package}/{package}_{version}_arm64.deb"
    return (f"Package: {package}\nVersion: {version}\nDepends: libc6,\n libdbus-1-3\n"
            f"Filename: {filename}\nSize: 123\nSHA256: {sha}\n")


class NewestTests(unittest.TestCase):
    def test_picks_the_highest_version_numerically(self):
        index = "\n".join([
            stanza("cloudflare-warp", "2026.9.3927.0", SHA_A),
            stanza("cloudflare-warp", "2026.10.12.0", SHA_B),
            stanza("cloudflare-mesh", "2027.1.1.0", SHA_A),
        ])
        version, filename, sha, size = pin.newest(pin.parse_index(index))
        self.assertEqual((version, sha, size), ("2026.10.12.0", SHA_B, 123))
        self.assertEqual(filename, "pool/bookworm/main/c/cloudflare-warp/cloudflare-warp_2026.10.12.0_arm64.deb")

    def test_skips_entries_that_could_inject_into_the_command(self):
        index = "\n".join([
            stanza("cloudflare-warp", "2026.9.3927.0", SHA_A),
            stanza("cloudflare-warp", "2027.1'$(id)'", SHA_B),
            stanza("cloudflare-warp", "2027.2.0.0", "not-a-sha"),
            stanza("cloudflare-warp", "2027.3.0.0", SHA_B, filename="pool/elsewhere/warp.deb"),
        ])
        self.assertEqual(pin.newest(pin.parse_index(index))[0], "2026.9.3927.0")

    def test_no_usable_package_fails(self):
        with self.assertRaises(SystemExit):
            pin.newest(pin.parse_index(stanza("cloudflare-mesh", "1.0", SHA_A)))


class RepinTests(unittest.TestCase):
    def setUp(self):
        with open(CATALOG, encoding="utf-8") as f:
            self.text = f.read()
        step = self.warp(self.text)
        self.version = step["description"].rsplit(" ", 1)[1]
        self.sha = step["command"].split("echo '", 1)[1][:64]

    @staticmethod
    def warp(text):
        return next(s for s in json.loads(text)["postinstall"] if s["uuid"] == pin.WARP_STEP_UUID)

    def test_moves_the_step_to_the_new_version(self):
        text, old = pin.repin(self.text, "2027.1.5.0", SHA_B)
        self.assertEqual(old, self.version)
        step = self.warp(text)
        self.assertEqual(step["description"], "Cloudflare WARP client 2027.1.5.0")
        self.assertEqual(step["command"].count("cloudflare-warp_2027.1.5.0_arm64.deb"), 2)
        self.assertIn(f"echo '{SHA_B}  warp.deb'", step["command"])
        self.assertNotIn(self.version, step["command"])
        self.assertNotIn(self.sha, text)

    def test_leaves_every_other_line_untouched(self):
        text, _ = pin.repin(self.text, "2027.1.5.0", SHA_B)
        old_lines, new_lines = self.text.splitlines(), text.splitlines()
        self.assertEqual(len(old_lines), len(new_lines))
        changed = [i for i, (a, b) in enumerate(zip(old_lines, new_lines)) if a != b]
        self.assertEqual(len(changed), 2)  # description and command
        self.assertEqual(self.warp(text)["uuid"], pin.WARP_STEP_UUID)

    def test_already_pinned_is_a_no_op(self):
        text, old = pin.repin(self.text, self.version, self.sha)
        self.assertIsNone(old)
        self.assertEqual(text, self.text)

    def test_same_version_with_a_new_sha_is_rewritten(self):
        text, old = pin.repin(self.text, self.version, SHA_B)
        self.assertEqual(old, self.version)
        self.assertIn(f"echo '{SHA_B}  warp.deb'", self.warp(text)["command"])


if __name__ == "__main__":
    unittest.main()
