#!/usr/bin/env python3
"""Unittests voor lib/py/nts_policy.py (issue #18). Draaien met:

    python3 -I tests/py/test_nts_policy.py

Geen netwerk en geen echte klokwijziging: set-clock wordt alleen met PRIMOUS_TEST_ROOT
aangeroepen en legt dan alleen vast.
"""

import io
import json
import os
import shutil
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stderr, redirect_stdout

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(ROOT, "lib", "py"))

import nts_policy as np_  # noqa: E402

POLICY = os.path.join(ROOT, "policy", "nts-providers.json")
NETWORK = os.path.join(ROOT, "policy", "network", "nts.json")
FIXTURE = os.path.join(ROOT, "tests", "fixtures", "nts", "providers-verified.json")
CHRONYC = os.path.join(ROOT, "tests", "fixtures", "nts", "chronyc")
FLOOR = np_.parse_utc("2026-12-08T00:00:00Z")


def run_cli(*argv):
    out, err = io.StringIO(), io.StringIO()
    with redirect_stdout(out), redirect_stderr(err):
        try:
            code = np_.main(list(argv))
        except SystemExit as exc:
            code = exc.code
    return code, out.getvalue(), err.getvalue()


def fixture_text(kind):
    with open(os.path.join(CHRONYC, f"synced.{kind}"), encoding="utf-8") as handle:
        return handle.read()


class RealPolicy(unittest.TestCase):
    def test_valid(self):
        self.assertEqual(run_cli("check-providers")[0], 0)

    def test_sources_match_issue(self):
        data = np_.load_providers(POLICY)
        hosts = {p["id"]: [s["host"] for s in p["sources"]] for p in data["providers"]}
        self.assertEqual(hosts, {
            "timenl": ["ntppool1.time.nl", "ntppool2.time.nl"],
            "netnod": ["sth1.nts.netnod.se", "gbg1.nts.netnod.se"],
            "ptb": ["ptbtime1.ptb.de", "ptbtime2.ptb.de"],
        })

    def test_nothing_usable_until_verified(self):
        code, out, _ = run_cli("eligible", "--order", "timenl,netnod,ptb")
        self.assertEqual(code, 0)
        result = json.loads(out)
        self.assertEqual(result["eligible"], [])
        reasons = {r["id"]: r["reasons"] for r in result["rejected"]}
        self.assertIn("open beslispunt M-NTS2", reasons["netnod"])
        self.assertIn("open beslispunt M-NTS2", reasons["ptb"])

    def test_render_refuses_unverified(self):
        code, _, err = run_cli("render-chrony", "--order", "timenl,netnod,ptb", "--min-sources", "3")
        self.assertEqual(code, 2)
        self.assertIn("niet bruikbaar", err)

    def test_network_policy_in_sync(self):
        self.assertEqual(run_cli("check-network-policy", NETWORK)[0], 0)
        policy = np_.load_json_file(NETWORK)
        ports = sorted({(d["protocol"], d["port"]) for d in policy["destinations"]})
        self.assertEqual(ports, [("tcp", 4460), ("udp", 123)])
        self.assertTrue(all(d["dynamic"] and "addresses" not in d for d in policy["destinations"]))
        self.assertEqual(len(policy["destinations"]), 6)


class Validation(unittest.TestCase):
    def load(self):
        with open(FIXTURE, encoding="utf-8") as handle:
            return json.load(handle)

    def assertInvalid(self, data, fragment):
        with self.assertRaises(np_.Invalid) as ctx:
            np_.validate_providers(data)
        self.assertIn(fragment, str(ctx.exception))

    def test_fixture_valid(self):
        np_.validate_providers(self.load())

    def test_ip_source_rejected(self):
        data = self.load()
        data["providers"][0]["sources"][0]["host"] = "192.0.2.1"
        self.assertInvalid(data, "geen IP-adres")

    def test_min_providers_floor(self):
        data = self.load()
        data["sync"]["min_providers"] = 1
        self.assertInvalid(data, "sync.min_providers")

    def test_bool_is_not_int(self):
        data = self.load()
        data["clock"]["max_offline_days"] = True
        self.assertInvalid(data, "max_offline_days")

    def test_duplicate_host_rejected(self):
        data = self.load()
        data["providers"][1]["sources"][0]["host"] = "a1.alpha.example.net"
        self.assertInvalid(data, "dubbel")

    def test_duplicate_key_rejected(self):
        with self.assertRaises(np_.Invalid):
            np_.load_json_text('{"a": 1, "a": 1}')


class Chrony(unittest.TestCase):
    def setUp(self):
        self.data = np_.load_providers(FIXTURE)

    def render(self, order=("timenl", "netnod"), minimum=3):
        return np_.render_chrony(self.data, list(order), minimum)

    def test_render_only_nts(self):
        text = self.render()
        servers = [line for line in text.splitlines() if line.startswith("server ")]
        self.assertEqual(len(servers), 4)
        self.assertTrue(all(line.endswith(" iburst nts") for line in servers))
        for line in ("authselectmode require", "minsources 3", "cmdport 0", "rtcsync"):
            self.assertIn(line + "\n", text)
        for forbidden in ("pool ", "sourcedir", "confdir", "nocerttimecheck", "ntstrustedcerts",
                          "nosystemcert", "maxchange"):
            self.assertNotIn(forbidden, text)
        self.assertEqual(np_.lint_chrony(text, self.data, 3), [])

    def test_render_refuses_ineligible_and_too_few(self):
        with self.assertRaises(np_.Invalid):
            self.render(("timenl", "ptb"))
        with self.assertRaises(np_.Invalid):
            self.render(("timenl",))
        with self.assertRaises(np_.Invalid):
            np_._min_sources("2")

    def test_lint_rejects_weakening(self):
        base = self.render()
        cases = {
            "zonder nts": ("server a1.alpha.example.net iburst nts", "server a1.alpha.example.net iburst"),
            "pool": ("rtcsync", "rtcsync\npool ntp.ubuntu.com iburst nts"),
            "ongeautoriseerd": ("server a1.alpha.example.net iburst nts", "server ntp.example.org iburst nts"),
            "ongeverifieerde provider": ("server a1.alpha.example.net iburst nts", "server g1.gamma.example.net iburst nts"),
            "nocerttimecheck": ("rtcsync", "rtcsync\nnocerttimecheck 1"),
            "ntstrustedcerts": ("rtcsync", "rtcsync\nntstrustedcerts /etc/chrony/x.crt"),
            "nosystemcert": ("rtcsync", "rtcsync\nnosystemcert"),
            "sourcedir": ("rtcsync", "rtcsync\nsourcedir /run/chrony-dhcp"),
            "confdir": ("rtcsync", "rtcsync\nconfdir /etc/chrony/conf.d"),
            "include": ("rtcsync", "rtcsync\ninclude /etc/chrony/x.conf"),
            "authselectmode mix": ("authselectmode require", "authselectmode mix"),
            "minsources 2": ("minsources 3", "minsources 2"),
            "geen cmdport 0": ("cmdport 0\n", ""),
            "refclock": ("rtcsync", "rtcsync\nrefclock PHC /dev/ptp0"),
            "local": ("rtcsync", "rtcsync\nlocal stratum 10"),
            "noselect-optie": ("server a1.alpha.example.net iburst nts", "server a1.alpha.example.net iburst nts prefer"),
        }
        for label, (old, new) in cases.items():
            with self.subTest(label):
                self.assertIn(old, base)
                self.assertNotEqual(np_.lint_chrony(base.replace(old, new, 1), self.data, 3), [], label)

    def test_lint_requires_config_minimum(self):
        text = self.render()
        self.assertNotEqual(np_.lint_chrony(text, self.data, 4), [])


class Clock(unittest.TestCase):
    def setUp(self):
        self.data = np_.load_providers(FIXTURE)
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp)

    def make(self, path, mtime=None, text=""):
        full = self.tmp + path
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w", encoding="utf-8") as handle:
            handle.write(text)
        if mtime is not None:
            os.utime(full, (mtime, mtime))

    def test_release_floor(self):
        self.assertTrue(np_.clock_check(self.data, self.tmp, FLOOR + 3600)["plausible"])
        result = np_.clock_check(self.data, self.tmp, FLOOR - 86400)
        self.assertFalse(result["plausible"])
        self.assertEqual(result["lower_bound_source"], "release_floor")

    def test_far_future_rejected(self):
        self.assertTrue(np_.clock_check(self.data, self.tmp, FLOOR + 399 * 86400)["plausible"])
        self.assertFalse(np_.clock_check(self.data, self.tmp, FLOOR + 401 * 86400)["plausible"])

    def test_later_floor_sources(self):
        later = FLOOR + 30 * 86400
        self.make("/var/lib/chrony/chrony.drift", later)
        result = np_.clock_check(self.data, self.tmp, FLOOR + 86400)
        self.assertFalse(result["plausible"])
        self.assertEqual(result["lower_bound_source"], "chrony_drift")
        self.make("/var/lib/apt/lists/archive_InRelease",
                  text="Origin: Ubuntu\nDate: Tue, 05 Oct 2027 12:00:00 UTC\n")
        result = np_.clock_check(self.data, self.tmp, later + 86400)
        self.assertFalse(result["plausible"])
        self.assertEqual(result["lower_bound_source"], "apt_inrelease_date")

    def test_parse_utc(self):
        self.assertEqual(np_.parse_utc("2026-12-08T00:00:00Z"), FLOOR)
        for bad in ("2026-12-08 00:00:00", "2026-13-01T00:00:00Z", "2026-12-08T00:00:00+01:00", ""):
            with self.assertRaises(np_.Invalid):
                np_.parse_utc(bad)

    def test_set_clock_only_records_in_test_context(self):
        os.environ["PRIMOUS_TEST_ROOT"] = self.tmp
        self.addCleanup(os.environ.pop, "PRIMOUS_TEST_ROOT", None)
        before = time.time()
        code, out, _ = run_cli("set-clock", "--utc", "2026-12-09T10:00:00Z", "--root", self.tmp,
                               "--now", str(FLOOR), "--file", FIXTURE)
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out)["offset_seconds"], np_.parse_utc("2026-12-09T10:00:00Z") - FLOOR)
        with open(os.path.join(self.tmp, "clock-set"), encoding="utf-8") as handle:
            self.assertEqual(handle.read().strip(), str(np_.parse_utc("2026-12-09T10:00:00Z")))
        self.assertLess(abs(time.time() - before), 60)

    def test_set_clock_refuses_implausible(self):
        os.environ["PRIMOUS_TEST_ROOT"] = self.tmp
        self.addCleanup(os.environ.pop, "PRIMOUS_TEST_ROOT", None)
        code, _, err = run_cli("set-clock", "--utc", "2020-01-01T00:00:00Z", "--root", self.tmp,
                               "--file", FIXTURE)
        self.assertEqual(code, 2)
        self.assertIn("niet aannemelijk", err)
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "clock-set")))


class SyncStatus(unittest.TestCase):
    def setUp(self):
        self.data = np_.load_providers(FIXTURE)
        self.tracking = fixture_text("tracking")
        self.sources = fixture_text("sources")
        self.authdata = fixture_text("authdata")

    def status(self, tracking=None, sources=None, authdata=None, minimum=3):
        return np_.sync_status(self.data, tracking if tracking is not None else self.tracking,
                               sources if sources is not None else self.sources,
                               authdata if authdata is not None else self.authdata, minimum)

    def test_synchronized(self):
        result = self.status()
        self.assertTrue(result["synchronized"], result["reasons"])
        self.assertEqual(result["selectable"], 3)
        self.assertEqual(result["providers"], ["netnod", "timenl"])

    def test_not_synchronised(self):
        tracking = "00000000,,0,0.0,0.0,0.0,0.0,0.0,0.0,0.0,1.0,1.0,0.0,Not synchronised\n"
        self.assertFalse(self.status(tracking=tracking)["synchronized"])

    def test_too_few_sources(self):
        sources = self.sources.replace("^,+,b1.beta", "^,-,b1.beta")
        result = self.status(sources=sources)
        self.assertFalse(result["synchronized"])
        self.assertIn("2 selecteerbare NTS-bronnen, minimaal 3", result["reasons"])

    def test_single_provider_is_not_enough(self):
        sources = self.sources.replace("^,+,b1.beta", "^,?,b1.beta")
        result = self.status(sources=sources, minimum=2)
        self.assertFalse(result["synchronized"])
        self.assertEqual(result["reasons"], ["bronnen van 1 provider(s), minimaal 2"])

    def test_without_nts_authentication(self):
        authdata = self.authdata.replace("b1.beta.example.net,NTS", "b1.beta.example.net,-")
        result = self.status(authdata=authdata)
        self.assertFalse(result["synchronized"])
        self.assertIn("bron b1.beta.example.net niet via NTS geauthenticeerd", result["reasons"])

    def test_no_cookies_after_nak(self):
        authdata = self.authdata.replace("a1.alpha.example.net,NTS,1,15,256,33m,0,0,8,64",
                                         "a1.alpha.example.net,NTS,1,15,256,33m,3,3,0,0")
        result = self.status(authdata=authdata)
        self.assertFalse(result["synchronized"])
        self.assertIn("geen geauthenticeerde actuele bron", result["reasons"])

    def test_unauthorized_source(self):
        sources = self.sources + "^,+,ntp.ubuntu.com,2,6,377,10,0.0,0.0,0.001\n"
        self.assertFalse(self.status(sources=sources)["synchronized"])

    def test_large_offset_and_distance(self):
        tracking = self.tracking.replace(",0.000012345,", ",0.250000000,", 1)
        self.assertFalse(self.status(tracking=tracking)["synchronized"])
        tracking = self.tracking.replace(",0.012000000,0.001500000,", ",0.400000000,0.400000000,")
        self.assertFalse(self.status(tracking=tracking)["synchronized"])

    def test_leap_and_garbage(self):
        self.assertFalse(self.status(tracking=self.tracking.replace("Normal", "Insert second"))["synchronized"])
        self.assertFalse(self.status(tracking="onzin\n")["synchronized"])
        self.assertFalse(self.status(tracking=self.tracking.replace(",2,", ",x,", 1))["synchronized"])


if __name__ == "__main__":
    unittest.main(verbosity=1)
