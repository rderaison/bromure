"""CWE-59: what the root OpenVPN and WireGuard agents restore over the
system resolver never sits in world-writable /tmp/bromure, and a planted
symlink is neither written through nor read. CWE-668: those backups live
on the /run tmpfs, so restoring them over /etc must not rely on a rename
across filesystems.

Run: python3 -B -m unittest discover -s Tests/GuestGraphicsTests -p "test_vpn_agent_state*" -v
"""

import errno
import importlib.util
import os
from pathlib import Path
import stat
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / "Sources/SandboxEngine/Resources/vm-setup/scripts"


def load_script(name):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), SCRIPTS / (name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


AGENTS = {name: load_script(name) for name in ("openvpn-agent", "wireguard-agent")}


class Sandbox:
    """Points an agent's paths into a temporary directory."""

    def __init__(self, agent, directory):
        self.agent, self.dir = agent, Path(directory)
        self.saved = {}
        tmp_bromure = self.dir / "tmp-bromure"
        tmp_bromure.mkdir()
        etc = self.dir / "etc"
        etc.mkdir()
        self.resolv = etc / "resolv.conf"
        self.resolv.write_text("nameserver 10.0.2.3\n")
        self.upstream = etc / "upstream.conf"
        self.upstream.write_text("nameserver 10.0.2.3\n")
        self.state = self.dir / "run-bromure-vpn"
        self.paths = {
            "STATE_DIR": str(self.state),
            "RESOLV_CONF": str(self.resolv),
            "RESOLV_CONF_BACKUP": str(self.state / "resolv.conf.backup"),
            "DNSMASQ_UPSTREAM": str(self.upstream),
            "DNSMASQ_UPSTREAM_BACKUP": str(self.state / "upstream.conf.backup"),
            "LOG_FILE": str(tmp_bromure / "agent.log"),
            "VPN_STATUS_FILE": str(tmp_bromure / "vpn-status"),
            "run": lambda cmd, quiet=False: (0, ""),
        }
        self.tmp_bromure = tmp_bromure

    def __enter__(self):
        for key, value in self.paths.items():
            self.saved[key] = getattr(self.agent, key)
            setattr(self.agent, key, value)
        return self

    def __exit__(self, *exc):
        for key, value in self.saved.items():
            setattr(self.agent, key, value)


class VPNAgentStateTests(unittest.TestCase):

    def test_root_state_is_not_in_tmp_bromure(self):
        for name, agent in AGENTS.items():
            with self.subTest(agent=name):
                self.assertFalse(agent.STATE_DIR.startswith("/tmp"))
                self.assertTrue(agent.DNSMASQ_UPSTREAM_BACKUP.startswith(agent.STATE_DIR + "/"))
                self.assertTrue(agent.RESOLV_CONF_BACKUP.startswith(agent.STATE_DIR + "/"))
        self.assertTrue(AGENTS["openvpn-agent"].OVPN_LOG.startswith(AGENTS["openvpn-agent"].STATE_DIR + "/"))

    def test_backups_are_private_and_restore_round_trips(self):
        for name, agent in AGENTS.items():
            with self.subTest(agent=name), tempfile.TemporaryDirectory() as directory, \
                    Sandbox(agent, directory) as box:
                agent.apply_vpn_dns(["10.8.0.1"])
                self.assertEqual(stat.S_IMODE(box.state.stat().st_mode), 0o700)
                self.assertIn("10.8.0.1", box.resolv.read_text())
                self.assertIn("10.8.0.1", box.upstream.read_text())
                agent.restore_dns()
                self.assertEqual(box.resolv.read_text(), "nameserver 10.0.2.3\n")
                self.assertEqual(box.upstream.read_text(), "nameserver 10.0.2.3\n")
                # Restored files stay readable by dnsmasq and resolver users.
                self.assertEqual(stat.S_IMODE(box.resolv.stat().st_mode), 0o644)
                self.assertEqual(stat.S_IMODE(box.upstream.stat().st_mode), 0o644)

    def test_restore_works_when_backups_are_on_another_filesystem(self):
        # In the guest STATE_DIR is on the /run tmpfs and /etc on the root
        # disk: a rename between them fails with EXDEV. Model that by
        # refusing any rename that changes directory.
        real_replace, real_rename = os.replace, os.rename

        def same_dir_only(real):
            def move(src, dst, *args, **kwargs):
                if os.path.dirname(os.path.abspath(src)) != os.path.dirname(os.path.abspath(dst)):
                    raise OSError(errno.EXDEV, os.strerror(errno.EXDEV), src)
                return real(src, dst, *args, **kwargs)
            return move

        for name, agent in AGENTS.items():
            with self.subTest(agent=name), tempfile.TemporaryDirectory() as directory, \
                    Sandbox(agent, directory) as box, \
                    mock.patch("os.replace", same_dir_only(real_replace)), \
                    mock.patch("os.rename", same_dir_only(real_rename)):
                agent.apply_vpn_dns(["10.8.0.1"])
                self.assertIn("10.8.0.1", box.resolv.read_text())
                agent.restore_dns()
                self.assertEqual(box.resolv.read_text(), "nameserver 10.0.2.3\n")
                self.assertEqual(box.upstream.read_text(), "nameserver 10.0.2.3\n")
                self.assertEqual(stat.S_IMODE(box.resolv.stat().st_mode), 0o644)
                self.assertEqual(stat.S_IMODE(box.upstream.stat().st_mode), 0o644)
                # Backups are consumed and no temporary file is left in /etc.
                self.assertFalse(Path(agent.RESOLV_CONF_BACKUP).exists())
                self.assertFalse(Path(agent.DNSMASQ_UPSTREAM_BACKUP).exists())
                self.assertEqual(sorted(p.name for p in box.resolv.parent.iterdir()),
                                 ["resolv.conf", "upstream.conf"])

    def test_planted_backup_symlink_is_replaced_not_followed(self):
        for name, agent in AGENTS.items():
            with self.subTest(agent=name), tempfile.TemporaryDirectory() as directory, \
                    Sandbox(agent, directory) as box:
                box.state.mkdir(mode=0o700)
                victim = box.dir / "victim"
                victim.write_text("root's file\n")
                Path(agent.RESOLV_CONF_BACKUP).symlink_to(victim)
                agent.apply_vpn_dns(["10.8.0.1"])
                self.assertEqual(victim.read_text(), "root's file\n")
                self.assertFalse(Path(agent.RESOLV_CONF_BACKUP).is_symlink())

    def test_state_dir_that_is_a_symlink_is_refused(self):
        for name, agent in AGENTS.items():
            with self.subTest(agent=name), tempfile.TemporaryDirectory() as directory, \
                    Sandbox(agent, directory) as box:
                elsewhere = box.dir / "elsewhere"
                elsewhere.mkdir()
                box.state.symlink_to(elsewhere)
                agent.apply_vpn_dns(["10.8.0.1"])
                self.assertEqual(list(elsewhere.iterdir()), [])
                self.assertEqual(box.resolv.read_text(), "nameserver 10.0.2.3\n")

    def test_status_and_log_do_not_write_through_symlinks(self):
        for name, agent in AGENTS.items():
            with self.subTest(agent=name), tempfile.TemporaryDirectory() as directory, \
                    Sandbox(agent, directory) as box:
                victim = box.dir / "victim"
                victim.write_text("root's file\n")
                Path(agent.VPN_STATUS_FILE + ".tmp").symlink_to(victim)
                Path(agent.VPN_STATUS_FILE).symlink_to(victim)
                Path(agent.LOG_FILE).symlink_to(victim)
                agent.write_vpn_status(True)
                agent.log("hello")
                self.assertEqual(victim.read_text(), "root's file\n")
                status = Path(agent.VPN_STATUS_FILE)
                self.assertFalse(status.is_symlink())
                self.assertEqual(status.read_text(), "ok\n")
                self.assertEqual(stat.S_IMODE(status.stat().st_mode), 0o644)


if __name__ == "__main__":
    unittest.main()
