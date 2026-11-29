"""Brave as a profile browser (GitHub issue #28): the host sends
browser="brave", config-agent must launch Brave's binary with the same
treatment as branded Chrome (policy-installed extensions, a non-default
user-data-dir so DevTools binds), Brave's Client Hints brand, and the
Brave-only policies — while Chromium and Chrome sessions are unchanged."""

import io
import json
import shlex
import unittest
from unittest.mock import patch

from test_guest_graphics import ROOT, chrome_env, config, load_script

MAC = ("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
       "(KHTML, like Gecko) Chrome/157.0.0.0 Safari/537.36")


def env_values(contents):
    values = {}
    for line in contents.splitlines():
        if "=" in line and not line.startswith(("export ", "#")):
            key, value = line.split("=", 1)
            values[key] = value
    return values


def dynamic_policy(cfg):
    stream = io.StringIO()
    with patch("builtins.open") as mocked_open, patch("os.makedirs"):
        mocked_open.return_value.__enter__.return_value = stream
        config.write_dynamic_policy(cfg)
    return json.loads(stream.getvalue())


class BraveBinaryTests(unittest.TestCase):
    def test_binary_mapping(self):
        self.assertEqual(config.browser_binary({}), "chromium-browser")
        self.assertEqual(config.browser_binary({"browser": "chrome"}), "google-chrome-stable")
        self.assertEqual(config.browser_binary({"browser": "brave"}), "brave-browser")
        self.assertEqual(config.browser_binary({"browser": "bogus"}), "chromium-browser")

    def test_branded_browsers(self):
        self.assertFalse(config.is_branded_browser({}))
        self.assertTrue(config.is_branded_browser({"browser": "chrome"}))
        self.assertTrue(config.is_branded_browser({"browser": "brave"}))

    def test_env_launches_brave_with_a_non_default_data_dir(self):
        env = env_values(chrome_env({"browser": "brave"}))
        self.assertEqual(env["BROWSER_BIN"], "brave-browser")
        self.assertIn(f"--user-data-dir={config.EPHEMERAL_CHROME_DIR}", env["EXTRA_FLAGS"])

    def test_persistent_profile_keeps_its_own_dir(self):
        env = env_values(chrome_env({"browser": "brave", "profileDir": "/mnt/profile"}))
        self.assertIn("--user-data-dir=/mnt/profile", env["EXTRA_FLAGS"])
        self.assertNotIn(config.EPHEMERAL_CHROME_DIR, env["EXTRA_FLAGS"])

    def test_extensions_are_policy_installed_not_command_line(self):
        with patch.object(config, "write_chrome_extension_forcelist") as forcelist:
            stream = io.StringIO()
            with patch("builtins.open") as mocked_open, \
                    patch.object(config, "installed_browser_version", return_value=(None, None)), \
                    patch.object(config, "virgl_video_device", return_value="/dev/dri/renderD129"):
                mocked_open.return_value.__enter__.return_value = stream
                config.write_chrome_env({"browser": "brave", "phishingGuard": True})
        self.assertTrue(forcelist.called)
        self.assertNotIn("--load-extension", stream.getvalue())

    def test_chromium_still_uses_load_extension(self):
        with patch.object(config, "write_chrome_extension_forcelist") as forcelist:
            stream = io.StringIO()
            with patch("builtins.open") as mocked_open, \
                    patch.object(config, "installed_browser_version", return_value=(None, None)), \
                    patch.object(config, "virgl_video_device", return_value="/dev/dri/renderD129"):
                mocked_open.return_value.__enter__.return_value = stream
                config.write_chrome_env({"phishingGuard": True})
        self.assertFalse(forcelist.called)
        self.assertIn("--load-extension", stream.getvalue())

    def test_brave_brand_in_client_hints(self):
        identity = config.browser_identity({"browser": "brave"}, MAC)
        self.assertEqual(identity["brands"], ["Chromium", "Brave"])
        identity = config.browser_identity({}, MAC)
        self.assertEqual(identity["brands"], ["Chromium"])

    def test_identity_agent_treats_brave_as_a_real_brand(self):
        agent = load_script("identity-agent")
        self.assertIn("Brave", agent.BRAND_NAMES)


class BravePolicyTests(unittest.TestCase):
    def test_brave_session_disables_tor_and_extras(self):
        policy = dynamic_policy({"browser": "brave"})
        self.assertIs(policy["TorDisabled"], True)
        self.assertIs(policy["BraveWalletDisabled"], True)
        self.assertIs(policy["BraveRewardsDisabled"], True)
        self.assertIs(policy["BraveVPNDisabled"], True)
        self.assertIs(policy["BraveAIChatEnabled"], False)

    def test_other_browsers_get_no_brave_policies(self):
        for cfg in ({}, {"browser": "chrome"}):
            policy = dynamic_policy(cfg)
            self.assertFalse(any(k.startswith("Brave") or k == "TorDisabled" for k in policy), cfg)

    def test_enrollment_token_stays_chrome_only(self):
        with patch("builtins.open") as mocked_open, patch("os.makedirs"):
            stream = io.StringIO()
            mocked_open.return_value.__enter__.return_value = stream
            config.write_dynamic_policy({"browser": "brave", "chromeEnrollmentToken": "tok"})
            opened = [c.args[0] for c in mocked_open.call_args_list]
        self.assertFalse(any("enrollment" in str(p) for p in opened))


class BraveCatalogTests(unittest.TestCase):
    def test_catalog_installs_brave_after_chrome(self):
        catalog = json.loads((ROOT / "Sources/SandboxEngine/Resources/browser-img-catalog.json").read_text())
        steps = {s["description"]: s for s in catalog["postinstall"]}
        brave = next(s for d, s in steps.items() if d.startswith("Brave"))
        chrome = next(s for d, s in steps.items() if d.startswith("Google Chrome"))
        self.assertGreater(brave["seq"], chrome["seq"])
        self.assertIn("apt-get install", brave["command"])
        self.assertIn("brave-browser", brave["command"])
        self.assertIn("arch=arm64", brave["command"])
        # Policies reach Brave through the shared /etc/chromium tree.
        self.assertIn("ln -s /etc/chromium /etc/brave", brave["command"])
        self.assertIn("test -e /etc/brave/policies/managed/bromure.json", brave["command"])


if __name__ == "__main__":
    unittest.main()
