"""Tests voor lib/py/apt_policy.py (issue #21).

Uitvoeren: python3 -I -m unittest discover -s tests/py -p 'test_apt_policy.py'
Alle tests werken op kopieën van tests/fixtures/apt in een tijdelijke map; de APT-
configuratie van de host wordt nooit gelezen of gewijzigd.
"""

import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.normpath(os.path.join(HERE, "..", ".."))
TOOL = os.path.join(REPO, "lib", "py", "apt_policy.py")
POLICY = os.path.join(REPO, "policy", "apt-sources.json")
NETWORK = os.path.join(REPO, "policy", "network", "apt_sources.json")
FIXTURES = os.path.join(REPO, "tests", "fixtures", "apt")


def sha256_file(path):
    with open(path, "rb") as handle:
        return hashlib.sha256(handle.read()).hexdigest()


class AptPolicyTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="primous-apt-test-")
        self.env = dict(os.environ, PRIMOUS_TEST_ROOT=self.tmp)

    def tearDown(self):
        shutil.rmtree(self.tmp)

    # --- hulpfuncties ---------------------------------------------------------

    def fixture(self, name):
        root = os.path.join(self.tmp, name)
        shutil.copytree(os.path.join(FIXTURES, name), root, symlinks=True)
        # Git bewaart geen lege mappen; op Ubuntu bestaat sources.list.d altijd.
        os.makedirs(os.path.join(root, "etc", "apt", "sources.list.d"), exist_ok=True)
        return root

    def run_tool(self, *args, root=None, policy=None):
        cmd = [sys.executable, "-I", TOOL]
        if root is not None:
            cmd += ["--root", root]
        if policy is not None:
            cmd += ["--policy", policy]
        cmd += list(args)
        return subprocess.run(cmd, capture_output=True, text=True, env=self.env, check=False)

    def audit(self, root, phase="final", **kw):
        res = self.run_tool("audit", "--arch", "amd64", "--phase", phase, root=root, **kw)
        self.assertIn(res.returncode, (0, 1), res.stderr)
        return res.returncode, json.loads(res.stdout)

    def ids(self, result, severity="critical"):
        return {f["id"] for f in result["findings"] if f["severity"] == severity}

    def plan(self, root, **kw):
        res = self.run_tool("plan", "--arch", "amd64", root=root, **kw)
        self.assertEqual(res.returncode, 0, res.stderr)
        return {a["path"]: a["action"] for a in json.loads(res.stdout)["actions"]}

    def apply_plan(self, root, **kw):
        """Testdubbel voor modules/apt_sources.sh apply: voert het plan uit op de testmap."""
        for path, action in self.plan(root, **kw).items():
            host = os.path.join(root, path.lstrip("/"))
            if action in ("write", "disable"):
                res = self.run_tool("content", "--arch", "amd64", "--path", path, root=root, **kw)
                self.assertEqual(res.returncode, 0, res.stderr)
                with open(host, "w", encoding="utf-8") as handle:
                    handle.write(res.stdout)
            elif action == "remove":
                os.remove(host)
            elif action == "manual":
                self.fail(f"handmatige actie voor {path}")

    def write(self, root, rel, text, mode=0o644):
        path = os.path.join(root, rel.lstrip("/"))
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)
        os.chmod(path, mode)
        return path

    def policy_with(self, mutate):
        with open(POLICY, encoding="utf-8") as handle:
            data = json.load(handle)
        mutate(data)
        path = os.path.join(self.tmp, "policy.json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(data, handle)
        return path

    # --- conforme systemen ------------------------------------------------------

    def test_conform_noble_and_jammy(self):
        for name in ("noble-conform", "jammy-conform"):
            root = self.fixture(name)
            code, result = self.audit(root)
            self.assertEqual(code, 0, result)
            self.assertTrue(result["ok"])
            self.assertEqual(set(self.plan(root).values()), {"keep"})
            self.assertEqual(self.run_tool("drift", "--arch", "amd64", root=root).returncode, 0)

    def test_render_uses_https_and_signed_by(self):
        root = self.fixture("noble-conform")
        res = self.run_tool("render", "--arch", "amd64", root=root)
        self.assertEqual(res.returncode, 0)
        self.assertIn("URIs: https://archive.ubuntu.com/ubuntu", res.stdout)
        self.assertIn("URIs: https://security.ubuntu.com/ubuntu", res.stdout)
        self.assertIn("Suites: noble-security", res.stdout)
        self.assertIn("Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg", res.stdout)
        self.assertNotIn("http://", res.stdout)
        self.assertNotIn("backports", res.stdout)

    # --- correctie en herhaalde uitvoering --------------------------------------

    def test_installer_sources_are_corrected_and_rerun_is_stable(self):
        for name in ("noble-installer", "jammy-installer"):
            root = self.fixture(name)
            code, result = self.audit(root)
            self.assertEqual(code, 1)
            self.assertIn("insecure-transport", self.ids(result))
            self.apply_plan(root)
            code, result = self.audit(root)
            self.assertEqual(code, 0, result)
            self.assertEqual(set(self.plan(root).values()), {"keep"}, name)

    def test_initial_phase_rejects_http(self):
        root = self.fixture("noble-installer")
        code, result = self.audit(root, phase="initial")
        self.assertEqual(code, 1)
        self.assertIn("insecure-transport", self.ids(result))
        self.assertNotIn("official-sources-drift", self.ids(result))

    # --- onveilige bronnen ------------------------------------------------------

    def test_unsafe_source_options_rejected(self):
        root = self.fixture("noble-conform")
        self.write(root, "/etc/apt/sources.list.d/x.list",
                   "deb [trusted=yes signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] "
                   "https://archive.ubuntu.com/ubuntu noble main\n")
        self.write(root, "/etc/apt/sources.list.d/y.sources",
                   "Types: deb\nURIs: https://archive.ubuntu.com/ubuntu\nSuites: noble\n"
                   "Components: main\nSigned-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg\n"
                   "Allow-Insecure: yes\nCheck-Valid-Until: no\n")
        code, result = self.audit(root)
        self.assertEqual(code, 1)
        details = [f["detail"] for f in result["findings"] if f["id"] == "unsafe-source-option"]
        self.assertEqual(len(details), 3, details)

    def test_signed_by_required_and_single_file(self):
        root = self.fixture("noble-conform")
        self.write(root, "/etc/apt/sources.list.d/a.list",
                   "deb https://archive.ubuntu.com/ubuntu noble main\n")
        self.write(root, "/etc/apt/sources.list.d/b.sources",
                   "Types: deb\nURIs: https://archive.ubuntu.com/ubuntu\nSuites: noble\nComponents: main\n"
                   "Signed-By:\n -----BEGIN PGP PUBLIC KEY BLOCK-----\n .\n abc\n -----END PGP PUBLIC KEY BLOCK-----\n")
        self.write(root, "/etc/apt/sources.list.d/c.list",
                   "deb [signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg,/tmp/x.gpg] "
                   "https://archive.ubuntu.com/ubuntu noble main\n")
        _code, result = self.audit(root)
        crit = self.ids(result)
        self.assertTrue({"signed-by-missing", "signed-by-embedded", "signed-by-invalid"} <= crit, crit)

    def test_keyring_problems(self):
        root = self.fixture("noble-conform")
        os.chmod(os.path.join(root, "usr/share/keyrings/ubuntu-archive-keyring.gpg"), 0o666)
        _code, result = self.audit(root)
        self.assertIn("keyring-invalid", self.ids(result))
        os.remove(os.path.join(root, "usr/share/keyrings/ubuntu-archive-keyring.gpg"))
        _code, result = self.audit(root)
        self.assertIn("keyring-invalid", self.ids(result))

    def test_wrong_keyring_for_official_source(self):
        root = self.fixture("noble-conform")
        self.write(root, "/etc/apt/sources.list.d/x.list",
                   "deb [signed-by=/usr/share/keyrings/ubuntu-pro-esm-apps.gpg] "
                   "https://archive.ubuntu.com/ubuntu noble main\n")
        _code, result = self.audit(root)
        self.assertIn("signed-by-mismatch", self.ids(result))

    def test_ppa_and_unknown_hosts_rejected_but_valid_entries_kept(self):
        root = self.fixture("noble-conform")
        self.write(root, "/etc/apt/sources.list.d/mixed.list",
                   "deb [signed-by=/usr/share/keyrings/ubuntu-pro-esm-infra.gpg] "
                   "https://esm.ubuntu.com/infra/ubuntu noble-infra-security main\n"
                   "deb [signed-by=/etc/apt/keyrings/ppa.gpg] https://ppa.launchpadcontent.net/x/y/ubuntu noble main\n")
        self.write(root, "/etc/apt/sources.list.d/mirror.list",
                   "deb [signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] "
                   "https://nl.archive.ubuntu.com/ubuntu noble main\n")
        code, result = self.audit(root)
        self.assertEqual(code, 1)
        details = " ".join(f["detail"] for f in result["findings"])
        self.assertIn("ongeautoriseerde PPA", details)
        self.assertIn("nl.archive.ubuntu.com", details)
        plan = self.plan(root)
        # Pro-bestand met ongeldige regel: geen automatische correctie.
        self.assertEqual(plan["/etc/apt/sources.list.d/mixed.list"], "manual")
        self.assertEqual(plan["/etc/apt/sources.list.d/mirror.list"], "disable")
        res = self.run_tool("content", "--arch", "amd64", "--path", "/etc/apt/sources.list.d/mirror.list", root=root)
        self.assertTrue(all(line.startswith("# primous-uitgeschakeld: ") for line in res.stdout.splitlines()))

    def test_suites_and_components(self):
        root = self.fixture("noble-conform")
        self.write(root, "/etc/apt/sources.list.d/p.list",
                   "deb [signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] "
                   "https://archive.ubuntu.com/ubuntu noble-proposed main\n"
                   "deb [signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] "
                   "https://archive.ubuntu.com/ubuntu noble partner\n"
                   "deb [signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] "
                   "https://archive.ubuntu.com/ubuntu jammy main\n")
        _code, result = self.audit(root)
        crit = self.ids(result)
        self.assertIn("suite-not-allowed", crit)
        self.assertIn("component-not-allowed", crit)

    def test_backports_is_warning_and_drift(self):
        root = self.fixture("noble-conform")
        path = os.path.join(root, "etc/apt/sources.list.d/ubuntu.sources")
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
        self.write(root, "/etc/apt/sources.list.d/ubuntu.sources",
                   text.replace("Suites: noble noble-updates", "Suites: noble noble-updates noble-backports"))
        code, result = self.audit(root)
        self.assertEqual(code, 1)
        self.assertIn("official-suite-outside-policy", self.ids(result, "warning"))
        self.assertIn("official-sources-drift", self.ids(result))
        self.assertEqual(self.run_tool("drift", "--arch", "amd64", root=root).returncode, 1)
        self.apply_plan(root)
        self.assertEqual(self.audit(root)[0], 0)

    def test_disabled_deb822_stanza_is_ignored(self):
        root = self.fixture("noble-conform")
        self.write(root, "/etc/apt/sources.list.d/off.sources",
                   "Types: deb\nURIs: http://example.org/debian\nSuites: stable\nComponents: main\nEnabled: no\n")
        self.assertEqual(self.audit(root)[0], 0)

    def test_unparseable_and_symlinked_sources(self):
        root = self.fixture("noble-conform")
        self.write(root, "/etc/apt/sources.list.d/bad.list", "rpm https://example.org x\n")
        os.symlink("/dev/null", os.path.join(root, "etc/apt/sources.list.d/link.list"))
        _code, result = self.audit(root)
        crit = self.ids(result)
        self.assertIn("source-unparseable", crit)
        self.assertIn("source-symlink", crit)
        plan = self.plan(root)
        self.assertEqual(plan["/etc/apt/sources.list.d/bad.list"], "manual")

    def test_foreign_entry_in_managed_file_is_not_overwritten(self):
        root = self.fixture("noble-conform")
        key = self.write(root, "/etc/apt/keyrings/vendor.gpg", "testsleutel\n")
        digest = sha256_file(key)
        policy = self.policy_with(lambda d: d["deployment_sources"].append({
            "id": "vendor", "uris": ["https://packages.example.org/apt"], "suites": ["stable"],
            "components": ["main"], "signed_by": "/etc/apt/keyrings/vendor.gpg", "signed_by_sha256": digest}))
        path = os.path.join(root, "etc/apt/sources.list.d/ubuntu.sources")
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
        self.write(root, "/etc/apt/sources.list.d/ubuntu.sources", text +
                   "\nTypes: deb\nURIs: https://packages.example.org/apt\nSuites: stable\nComponents: main\n"
                   "Signed-By: /etc/apt/keyrings/vendor.gpg\n")
        self.assertEqual(self.plan(root, policy=policy)["/etc/apt/sources.list.d/ubuntu.sources"], "manual")

    # --- deploymentbronnen ------------------------------------------------------

    def test_approved_deployment_source_is_kept_and_verified(self):
        root = self.fixture("noble-conform")
        key = self.write(root, "/etc/apt/keyrings/vendor.gpg", "testsleutel\n")
        digest = sha256_file(key)
        policy = self.policy_with(lambda d: d["deployment_sources"].append({
            "id": "vendor", "uris": ["https://packages.example.org/apt"], "suites": ["stable"],
            "components": ["main"], "signed_by": "/etc/apt/keyrings/vendor.gpg", "signed_by_sha256": digest}))
        self.write(root, "/etc/apt/sources.list.d/vendor.sources",
                   "Types: deb\nURIs: https://packages.example.org/apt\nSuites: stable\nComponents: main\n"
                   "Signed-By: /etc/apt/keyrings/vendor.gpg\n")
        code, result = self.audit(root, policy=policy)
        self.assertEqual(code, 0, result)
        self.assertEqual(self.plan(root, policy=policy)["/etc/apt/sources.list.d/vendor.sources"], "keep")
        # Herhaalde correctie van een installer-systeem behoudt de deploymentbron.
        self.apply_plan(root, policy=policy)
        self.assertTrue(os.path.exists(os.path.join(root, "etc/apt/sources.list.d/vendor.sources")))
        self.assertEqual(self.audit(root, policy=policy)[0], 0)
        # Gewijzigde sleutel: checksum klopt niet meer.
        self.write(root, "/etc/apt/keyrings/vendor.gpg", "andere sleutel\n")
        _code, result = self.audit(root, policy=policy)
        self.assertIn("keyring-invalid", self.ids(result))
        # Zonder goedkeuring is dezelfde bron ongeautoriseerd.
        _code, result = self.audit(root)
        self.assertIn("unauthorized-source", self.ids(result))

    def test_deployment_policy_requires_separate_keys(self):
        def shared(d):
            d["deployment_sources"].append({
                "id": "a", "uris": ["https://a.example.org/apt"], "suites": ["stable"], "components": [],
                "signed_by": "/usr/share/keyrings/ubuntu-archive-keyring.gpg", "signed_by_sha256": "0" * 64})
        res = self.run_tool("policy-check", policy=self.policy_with(shared))
        self.assertEqual(res.returncode, 2)

        def twice(d):
            for name in ("a", "b"):
                d["deployment_sources"].append({
                    "id": name, "uris": [f"https://{name}.example.org/apt"], "suites": ["stable"],
                    "components": [], "signed_by": "/etc/apt/keyrings/shared.gpg", "signed_by_sha256": "0" * 64})
        res = self.run_tool("policy-check", policy=self.policy_with(twice))
        self.assertEqual(res.returncode, 2)

        def http(d):
            d["deployment_sources"].append({
                "id": "a", "uris": ["http://a.example.org/apt"], "suites": ["stable"], "components": [],
                "signed_by": "/etc/apt/keyrings/a.gpg", "signed_by_sha256": "0" * 64})
        self.assertEqual(self.run_tool("policy-check", policy=self.policy_with(http)).returncode, 2)

    # --- globale sleutels en APT-opties ----------------------------------------

    def test_global_trusted_keys(self):
        root = self.fixture("noble-conform")
        self.write(root, "/etc/apt/trusted.gpg.d/vendor.gpg", "x\n")
        self.write(root, "/etc/apt/trusted.gpg", "x\n")
        self.write(root, "/etc/apt/trusted.gpg.d/README", "geen sleutel\n")
        _code, result = self.audit(root)
        paths = {f["path"] for f in result["findings"] if f["id"] == "global-keyring"}
        self.assertEqual(paths, {"/etc/apt/trusted.gpg", "/etc/apt/trusted.gpg.d/vendor.gpg"})
        plan = self.plan(root)
        self.assertEqual(plan["/etc/apt/trusted.gpg.d/vendor.gpg"], "remove")
        self.assertNotIn("/etc/apt/trusted.gpg.d/ubuntu-keyring-2018-archive.gpg", plan)
        self.apply_plan(root)
        self.assertEqual(self.audit(root)[0], 0)

    def test_unsafe_apt_options(self):
        cases = [
            'Acquire::AllowInsecureRepositories "true";\n',
            'APT::Get::AllowUnauthenticated "1";\n',
            'Acquire { https { Verify-Peer "false"; }; };\n',
            'Acquire::https::archive.ubuntu.com::Verify-Host "no";\n',
            'Acquire::Check-Valid-Until "false";\n',
            'Dir::Etc::TrustedParts "/tmp/keys";\n',
            '#include "/tmp/elders.conf";\n',
            'Acquire::AllowInsecureRepositories "true"\n',  # niet te parsen: ';' ontbreekt
        ]
        for text in cases:
            root = self.fixture("noble-conform")
            self.write(root, "/etc/apt/apt.conf.d/99test", text)
            code, result = self.audit(root)
            self.assertEqual(code, 1, text)
            self.assertTrue(self.ids(result) & {"unsafe-apt-option", "apt-conf-include", "apt-conf-unparseable"}, text)
            self.assertEqual(self.plan(root)["/etc/apt/apt.conf.d/99test"], "manual")
            shutil.rmtree(root)

    def test_safe_apt_options_and_ignored_names(self):
        root = self.fixture("noble-conform")
        self.write(root, "/etc/apt/apt.conf.d/50safe",
                   '// commentaar\n/* blok */\nAcquire::Check-Valid-Until "true";\n'
                   'Acquire::https::Verify-Peer "true";\nAPT::Periodic::Update-Package-Lists "1";\n'
                   '#clear Unattended-Upgrade::Allowed-Origins;\nUnattended-Upgrade::Origins-Pattern { "origin=Ubuntu"; };\n')
        self.write(root, "/etc/apt/apt.conf.d/99test.disabled", 'Acquire::AllowInsecureRepositories "true";\n')
        self.assertEqual(self.audit(root)[0], 0)

    # --- Ubuntu Pro --------------------------------------------------------------

    def test_pro_phase_and_invalid_pro_sources(self):
        root = self.fixture("noble-installer")
        code, result = self.audit(root, phase="pro")
        # Officiële drift telt niet in de Pro-fase, http wel.
        self.assertNotIn("official-sources-drift", self.ids(result))
        root = self.fixture("jammy-conform")
        self.write(root, "/etc/apt/sources.list.d/ubuntu-esm-infra.list",
                   "deb [signed-by=/usr/share/keyrings/ubuntu-pro-esm-infra.gpg] "
                   "http://esm.ubuntu.com/infra/ubuntu jammy-infra-security main\n")
        self.write(root, "/etc/apt/sources.list.d/ubuntu-fips.list",
                   "deb [signed-by=/usr/share/keyrings/ubuntu-pro-fips.gpg] "
                   "https://esm.ubuntu.com/fips/ubuntu jammy main\n")
        code, result = self.audit(root, phase="pro")
        self.assertEqual(code, 1)
        self.assertTrue({"insecure-transport", "unauthorized-source"} <= self.ids(result))

    def test_missing_pro_sources_is_warning(self):
        root = self.fixture("noble-conform")
        for name in ("ubuntu-esm-infra.sources", "ubuntu-esm-apps.sources"):
            os.remove(os.path.join(root, "etc/apt/sources.list.d", name))
        code, result = self.audit(root)
        self.assertEqual(code, 0)
        self.assertIn("pro-service-missing", self.ids(result, "warning"))

    # --- release, architectuur en beleid ---------------------------------------

    def test_unsupported_release_and_architecture(self):
        root = self.fixture("noble-conform")
        self.write(root, "/etc/os-release", 'ID=ubuntu\nVERSION_ID="26.04"\n')
        res = self.run_tool("audit", "--arch", "amd64", root=root)
        self.assertEqual(res.returncode, 2)
        self.assertIn("26.04", res.stderr)
        root = self.fixture("jammy-conform")
        self.assertEqual(self.run_tool("audit", "--arch", "arm64", root=root).returncode, 2)
        self.write(root, "/etc/os-release", 'ID=debian\nVERSION_ID="12"\n')
        self.assertEqual(self.run_tool("audit", "--arch", "amd64", root=root).returncode, 2)

    def test_strict_policy_json(self):
        root = self.fixture("noble-conform")
        with open(POLICY, encoding="utf-8") as handle:
            text = handle.read()
        bad = {
            "dupe": text.replace('"schema_version": 1,', '"schema_version": 1, "schema_version": 1,', 1),
            "nan": text.replace('"schema_version": 1', '"schema_version": NaN', 1),
            "unknown": text.replace('"schema_version": 1,', '"schema_version": 1, "extra": true,', 1),
            "float": text.replace('"schema_version": 1', '"schema_version": 1.0', 1),
        }
        for name, content in bad.items():
            path = os.path.join(self.tmp, f"{name}.json")
            with open(path, "w", encoding="utf-8") as handle:
                handle.write(content)
            res = self.run_tool("audit", "--arch", "amd64", root=root, policy=path)
            self.assertEqual(res.returncode, 2, name)

    def test_network_policy_matches_endpoints(self):
        self.assertEqual(self.run_tool("policy-check", "--network", NETWORK).returncode, 0)
        with open(NETWORK, encoding="utf-8") as handle:
            data = json.load(handle)
        data["destinations"].append({"purpose": "x", "protocol": "tcp", "port": 443,
                                     "hosts": ["ppa.launchpadcontent.net"], "dynamic": True})
        path = os.path.join(self.tmp, "net.json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(data, handle)
        self.assertEqual(self.run_tool("policy-check", "--network", path).returncode, 2)

    def test_endpoint_validation(self):
        ok = self.run_tool("check-endpoint", "security.ubuntu.com", "185.125.190.81", "2620:2d:4000:1::101")
        self.assertEqual(ok.returncode, 0, ok.stderr)
        for args in (("example.org", "93.184.215.14"), ("esm.ubuntu.com", "127.0.0.1"),
                     ("esm.ubuntu.com", "192.168.1.1"), ("esm.ubuntu.com", "fe80::1"),
                     ("esm.ubuntu.com", "224.0.0.1"), ("esm.ubuntu.com", "geen-ip")):
            self.assertEqual(self.run_tool("check-endpoint", *args).returncode, 1, args)

    def test_check_file_validates_candidate(self):
        root = self.fixture("noble-conform")
        good = os.path.join(root, "etc/apt/sources.list.d/ubuntu.sources")
        res = self.run_tool("check-file", "--arch", "amd64", "--target", "/etc/apt/sources.list.d/ubuntu.sources",
                            good, root=root)
        self.assertEqual(res.returncode, 0, res.stderr)
        bad = self.write(root, "/tmp/kandidaat", "deb http://archive.ubuntu.com/ubuntu noble main\n")
        res = self.run_tool("check-file", "--arch", "amd64", "--target", "/etc/apt/sources.list", bad, root=root)
        self.assertEqual(res.returncode, 1)

    def test_managed_paths_lists_only_changes(self):
        root = self.fixture("jammy-installer")
        res = self.run_tool("managed-paths", "--arch", "amd64", root=root)
        self.assertEqual(res.returncode, 0)
        self.assertEqual(sorted(filter(None, res.stdout.split("\0"))),
                         ["/etc/apt/sources.list", "/etc/apt/sources.list.d/ubuntu.sources"])


if __name__ == "__main__":
    unittest.main()
