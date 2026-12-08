"""Tests voor lib/py/updates_policy.py (issue #22).

Uitvoeren: python3 -I -m unittest discover -s tests/py -p 'test_updates_policy.py'
Alle tests werken in een tijdelijke map; de APT- en systemd-configuratie van de host
wordt nooit gewijzigd. De test met het echte `apt-config` leest via APT_CONFIG
uitsluitend een tijdelijke configuratiemap.
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", ".."))
TOOL = os.path.join(REPO, "lib", "py", "updates_policy.py")
POLICY = os.path.join(REPO, "policy", "unattended-upgrades.json")
NETWORK = os.path.join(REPO, "policy", "network", "auto_updates.json")
FIXTURES = os.path.join(REPO, "tests", "fixtures", "updates")
APT_POLICY = os.path.join(FIXTURES, "apt-sources.json")

UU = "/etc/apt/apt.conf.d/52primous-unattended-upgrades"
PERIODIC = "/etc/apt/apt.conf.d/21primous-periodic"


class UpdatesPolicyTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="primous-updates-test-")

    def tearDown(self):
        shutil.rmtree(self.tmp)

    def run_tool(self, *args, root=None, policy=None, stdin=None, env=None):
        cmd = [sys.executable, "-I", TOOL]
        if root is not None:
            cmd += ["--root", root]
        if policy is not None:
            cmd += ["--policy", policy]
        cmd += list(args)
        return subprocess.run(cmd, capture_output=True, text=True, input=stdin, env=env, check=False)

    def root(self, release="noble", managed=True):
        root = os.path.join(self.tmp, f"root-{release}")
        shutil.copytree(os.path.join(FIXTURES, "ubuntu-default"), root)
        shutil.copy(os.path.join(FIXTURES, release, "etc/os-release"), os.path.join(root, "etc/os-release"))
        if managed:
            for path in self.managed(root):
                self.install(root, path)
        return root

    def managed(self, root):
        res = self.run_tool("managed-paths", root=root)
        self.assertEqual(res.returncode, 0, res.stderr)
        return [p for p in res.stdout.split("\0") if p]

    def install(self, root, path):
        res = self.run_tool("content", "--path", path, root=root)
        self.assertEqual(res.returncode, 0, res.stderr)
        host = os.path.join(root, path.lstrip("/"))
        os.makedirs(os.path.dirname(host), exist_ok=True)
        with open(host, "w", encoding="utf-8") as handle:
            handle.write(res.stdout)

    def dump(self, name):
        with open(os.path.join(FIXTURES, name), encoding="utf-8") as handle:
            return handle.read()

    def audit(self, root, dump_text, apt_policy=APT_POLICY, policy=None):
        args = ["audit", "--dump", "-", "--format", "json"]
        if apt_policy is not None:
            args += ["--apt-policy", apt_policy]
        res = self.run_tool(*args, root=root, stdin=dump_text, policy=policy)
        self.assertIn(res.returncode, (0, 1), res.stderr)
        return res.returncode, json.loads(res.stdout)

    def ids(self, result):
        return {f["id"] for f in result["findings"] if f["severity"] == "critical"}

    # --- gewenste inhoud ------------------------------------------------------

    def test_rendered_config_only_security_origins_and_no_reboot(self):
        root = self.root(managed=False)
        text = self.run_tool("content", "--path", UU, root=root).stdout
        self.assertIn("#clear Unattended-Upgrade::Allowed-Origins;", text)
        self.assertIn("archive=noble-security,site=security.ubuntu.com", text)
        self.assertIn("archive=noble-infra-security,site=esm.ubuntu.com", text)
        self.assertIn("archive=noble-apps-security,site=esm.ubuntu.com", text)
        self.assertNotIn("noble-updates", text)
        self.assertNotIn("archive=noble,", text)
        self.assertIn('Unattended-Upgrade::Automatic-Reboot "false";', text)
        periodic = self.run_tool("content", "--path", PERIODIC, root=root).stdout
        self.assertIn('APT::Periodic::Unattended-Upgrade "1";', periodic)

    # --- effectieve configuratie --------------------------------------------------

    def test_conform_noble_and_jammy(self):
        for release in ("noble", "jammy"):
            root = self.root(release)
            code, result = self.audit(root, self.dump(f"dump-{release}-conform.txt"))
            self.assertEqual(code, 0, result)
            self.assertEqual(self.run_tool("drift", root=root).returncode, 0)

    def test_ubuntu_default_is_rejected(self):
        root = self.root()
        code, result = self.audit(root, self.dump("dump-ubuntu-default.txt"))
        self.assertEqual(code, 1)
        crit = self.ids(result)
        self.assertTrue({"origin-not-allowed", "origin-missing", "automatic-reboot-unset", "unsafe-uu-option"} <= crit, crit)
        details = " ".join(f["detail"] for f in result["findings"])
        self.assertIn("${distro_id}:${distro_codename}", details)  # release-pocket (M-APT4)

    def test_regular_and_deployment_origins_rejected(self):
        root = self.root()
        base = self.dump("dump-noble-conform.txt")
        for extra in ("origin=Ubuntu,archive=noble-updates", "origin=Vendor,site=packages.example.org",
                      "origin=Ubuntu,label=Ubuntu,archive=noble-security"):
            text = base + f'Unattended-Upgrade::Origins-Pattern:: "{extra}";\n'
            code, result = self.audit(root, text)
            self.assertEqual(code, 1, extra)
            self.assertIn("origin-not-allowed", self.ids(result))
        text = base + 'Unattended-Upgrade::Allowed-Origins:: "Vendor:stable";\n'
        self.assertIn("origin-not-allowed", self.ids(self.audit(root, text)[1]))

    def test_automatic_reboot_and_schedule(self):
        root = self.root()
        base = self.dump("dump-noble-conform.txt")
        cases = {
            'Unattended-Upgrade::Automatic-Reboot "true";\n': "automatic-reboot",
            'Unattended-Upgrade::InstallOnShutdown "1";\n': "automatic-reboot",
            'Unattended-Upgrade::Allow-downgrade "true";\n': "unsafe-uu-option",
            'APT::Periodic::Unattended-Upgrade "0";\n': "periodic-not-daily",
            'APT::Periodic::Update-Package-Lists "7";\n': "periodic-not-daily",
            'APT::Periodic::Enable "0";\n': "periodic-disabled",
        }
        for extra, code_id in cases.items():
            code, result = self.audit(root, base + extra)
            self.assertEqual(code, 1, extra)
            self.assertIn(code_id, self.ids(result), extra)

    def test_missing_origin(self):
        root = self.root()
        text = "\n".join(l for l in self.dump("dump-noble-conform.txt").splitlines() if "UbuntuESMApps" not in l) + "\n"
        code, result = self.audit(root, text)
        self.assertEqual(code, 1)
        self.assertIn("origin-missing", self.ids(result))

    def test_dump_required_and_strict(self):
        root = self.root()
        res = self.run_tool("audit", "--apt-policy", APT_POLICY, root=root)
        self.assertEqual(res.returncode, 1)
        self.assertIn("effective-config-unchecked", res.stdout)
        res = self.run_tool("audit", "--dump", "-", root=root, stdin="geen geldige regel\n")
        self.assertEqual(res.returncode, 2)

    # --- samenhang met het pakketbronbeleid (#21) --------------------------------

    def test_apt_policy_missing_is_not_implemented(self):
        root = self.root()
        code, result = self.audit(root, self.dump("dump-noble-conform.txt"), apt_policy=os.path.join(self.tmp, "ontbreekt.json"))
        self.assertEqual(code, 1)
        self.assertIn("apt-policy-missing", self.ids(result))
        self.assertIn("not_implemented", json.dumps(result))

    def test_origin_outside_apt_policy(self):
        with open(APT_POLICY, encoding="utf-8") as handle:
            data = json.load(handle)
        data["pro"]["services"] = [s for s in data["pro"]["services"] if s["id"] != "esm-apps"]
        data["pro"]["expected_services"] = ["esm-infra"]
        path = os.path.join(self.tmp, "apt.json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(data, handle)
        root = self.root()
        code, result = self.audit(root, self.dump("dump-noble-conform.txt"), apt_policy=path)
        self.assertEqual(code, 1)
        self.assertIn("origin-outside-apt-policy", self.ids(result))

    # --- beheerde bestanden en drift ---------------------------------------------

    def test_drift_and_check_file(self):
        root = self.root()
        host = os.path.join(root, UU.lstrip("/"))
        with open(host, "a", encoding="utf-8") as handle:
            handle.write('Unattended-Upgrade::Automatic-Reboot "true";\n')
        res = self.run_tool("drift", root=root)
        self.assertEqual(res.returncode, 1)
        self.assertEqual(json.loads(res.stdout)["findings"][0]["path"], UU)
        self.assertEqual(self.run_tool("check-file", "--target", UU, host, root=root).returncode, 1)
        self.install(root, UU)
        self.assertEqual(self.run_tool("check-file", "--target", UU, host, root=root).returncode, 0)
        self.assertEqual(self.run_tool("check-file", "--target", "/etc/passwd", host, root=root).returncode, 1)
        os.remove(host)
        os.symlink("/dev/null", host)
        code, result = self.audit(root, self.dump("dump-noble-conform.txt"))
        self.assertIn("managed-file-invalid", self.ids(result))

    def test_lock_dropin_contents(self):
        root = self.root()
        paths = self.managed(root)
        self.assertIn("/etc/systemd/system/apt-daily-upgrade.service.d/50-primous-lock.conf", paths)
        self.assertIn("/etc/systemd/system/apt-daily.service.d/50-primous-lock.conf", paths)
        text = self.run_tool("content", "--path", paths[-1], root=root).stdout
        self.assertIn("ExecCondition=/bin/sh -c 'test ! -e /run/primous/primous.lock || exec /usr/bin/flock --nonblock", text)
        self.assertNotIn("$", text)  # systemd zou $ expanderen

    # --- beleid -------------------------------------------------------------------

    def test_policy_validation(self):
        with open(POLICY, encoding="utf-8") as handle:
            text = handle.read()
        data = json.loads(text)
        bad = []
        d = json.loads(text)
        d["origins"][0]["archive"] = "{codename}-updates"
        bad.append(json.dumps(d))
        d = json.loads(text)
        d["origins"][0]["archive"] = "*"
        bad.append(json.dumps(d))
        d = json.loads(text)
        d["extra"] = 1
        bad.append(json.dumps(d))
        bad.append(text.replace('"schema_version": 1,', '"schema_version": 1, "schema_version": 1,', 1))
        bad.append(text.replace('"schema_version": 1', '"schema_version": Infinity', 1))
        d = json.loads(text)
        d["uu_file"] = "/etc/apt/apt.conf.d/x.disabled"
        bad.append(json.dumps(d))
        for i, content in enumerate(bad):
            path = os.path.join(self.tmp, f"bad{i}.json")
            with open(path, "w", encoding="utf-8") as handle:
                handle.write(content)
            self.assertEqual(self.run_tool("policy-check", policy=path).returncode, 2, content[:80])
        self.assertTrue(data["origins"])

    def test_network_policy(self):
        self.assertEqual(self.run_tool("policy-check", "--network", NETWORK).returncode, 0)
        with open(NETWORK, encoding="utf-8") as handle:
            data = json.load(handle)
        data["destinations"] = [d for d in data["destinations"] if "esm.ubuntu.com" not in d["hosts"]]
        path = os.path.join(self.tmp, "net.json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(data, handle)
        self.assertEqual(self.run_tool("policy-check", "--network", path).returncode, 2)

    def test_unsupported_release(self):
        root = self.root(managed=False)
        with open(os.path.join(root, "etc/os-release"), "w", encoding="utf-8") as handle:
            handle.write('ID=ubuntu\nVERSION_ID="26.04"\n')
        self.assertEqual(self.run_tool("managed-paths", root=root).returncode, 2)

    # --- echte apt-config (alleen een tijdelijke configuratiemap) ---------------

    def test_real_apt_config_clears_default_origins(self):
        # Bewust alleen systeempaden: nooit een testdubbel uit tests/doubles.
        apt_config = shutil.which("apt-config", path="/usr/bin:/bin")
        if apt_config is None:
            self.skipTest("apt-config niet beschikbaar")
        for managed, expected in ((True, 0), (False, 1)):
            root = self.root(managed=managed)
            conf = os.path.join(self.tmp, f"apt-{managed}.conf")
            with open(conf, "w", encoding="utf-8") as handle:
                handle.write(f'Dir::Etc "{root}/etc/apt/";\nDir::Etc::main "/dev/null";\n')
            env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "APT_CONFIG": conf, "LC_ALL": "C"}
            dump = subprocess.run([apt_config, "dump"], capture_output=True, text=True, env=env, check=True).stdout
            self.assertNotIn("Unattended-Upgrade::Allowed-Origins:: \"${distro_id}:${distro_codename}\"", dump if managed else "")
            code, result = self.audit(root, dump)
            self.assertEqual(code, expected, result)
            shutil.rmtree(root)


if __name__ == "__main__":
    unittest.main()
