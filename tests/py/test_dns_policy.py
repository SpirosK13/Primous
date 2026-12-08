#!/usr/bin/env python3
"""Unittests voor lib/py/dns_policy.py (issue #17). Draaien met:

    python3 -I tests/py/test_dns_policy.py

Geen netwerkverkeer naar buiten: de DoT-probe wordt getest tegen een lokale TLS-server
op 127.0.0.1 met een tijdelijk, in de test aangemaakt certificaat (vereist openssl;
anders worden alleen die tests overgeslagen).
"""

import copy
import io
import json
import os
import shutil
import socket
import ssl
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import unittest
from contextlib import redirect_stderr, redirect_stdout

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(ROOT, "lib", "py"))

import dns_policy as dp  # noqa: E402

POLICY = os.path.join(ROOT, "policy", "dns-providers.json")
NETWORK = os.path.join(ROOT, "policy", "network", "dns.json")
FIXTURE = os.path.join(ROOT, "tests", "fixtures", "dns", "providers-verified.json")


def run_cli(*argv, stdin=""):
    out, err = io.StringIO(), io.StringIO()
    old_stdin = sys.stdin
    sys.stdin = io.StringIO(stdin)
    try:
        with redirect_stdout(out), redirect_stderr(err):
            try:
                code = dp.main(list(argv))
            except SystemExit as exc:
                code = exc.code
    finally:
        sys.stdin = old_stdin
    return code, out.getvalue(), err.getvalue()


class TempDir(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.tmp)

    def write(self, name, text):
        path = os.path.join(self.tmp, name)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)
        return path


class RealPolicy(unittest.TestCase):
    def test_policy_valid(self):
        self.assertEqual(run_cli("check-providers")[0], 0)

    def test_order_matches_issue(self):
        ids = [p["id"] for p in dp.load_providers(POLICY)["providers"]]
        self.assertEqual(ids, ["quad9_unfiltered", "restena", "digitalcourage"])
        quad9 = dp.provider_by_id(dp.load_providers(POLICY), "quad9_unfiltered")
        self.assertEqual(quad9["tls_name"], "dns10.quad9.net")
        self.assertEqual([a["address"] for a in quad9["addresses"]],
                         ["9.9.9.10", "149.112.112.10", "2620:fe::10", "2620:fe::fe:10"])

    def test_no_provider_activatable_until_verified(self):
        # Fail closed: zonder verificatie op VM #25 en met open beslispunten is niets activeerbaar.
        code, out, _ = run_cli("eligible", "--order", "quad9_unfiltered,restena,digitalcourage")
        self.assertEqual(code, 0)
        result = json.loads(out)
        self.assertEqual(result["eligible"], [])
        reasons = {r["id"]: r["reasons"] for r in result["rejected"]}
        self.assertIn("open beslispunt M-DNS3", reasons["quad9_unfiltered"])
        self.assertIn("open beslispunt M-DNS4", reasons["restena"])
        self.assertIn("open beslispunt M-DNS4", reasons["digitalcourage"])

    def test_render_refuses_unverified_provider(self):
        code, _, err = run_cli("render-resolved", "--provider", "quad9_unfiltered")
        self.assertEqual(code, 2)
        self.assertIn("niet activeerbaar", err)

    def test_network_policy_in_sync(self):
        self.assertEqual(run_cli("check-network-policy", NETWORK)[0], 0)

    def test_network_policy_excludes_unconfirmed_address(self):
        policy = dp.load_json_file(NETWORK)
        addresses = [a for d in policy["destinations"] for a in d["addresses"]]
        self.assertNotIn("2a01:4f8:251:554::2", addresses)
        for dest in policy["destinations"]:
            self.assertEqual((dest["protocol"], dest["port"], dest["dynamic"]), ("tcp", 853, False))
        self.assertEqual(policy["module"], "dns")

    def test_resolver_undecided(self):
        code, out, _ = run_cli("resolver", "definitive")
        self.assertEqual((code, out.strip()), (0, "undecided"))

    def test_bogus_name_pending(self):
        self.assertIsNone(dp.load_providers(POLICY)["health"]["bogus_test_name"])


class ProviderValidation(TempDir):
    def load(self):
        with open(FIXTURE, encoding="utf-8") as handle:
            return json.load(handle)

    def assertInvalid(self, data, fragment):
        with self.assertRaises(dp.Invalid) as ctx:
            dp.validate_providers(data)
        self.assertIn(fragment, str(ctx.exception))

    def test_fixture_valid(self):
        dp.validate_providers(self.load())

    def test_duplicate_key_rejected(self):
        with self.assertRaises(dp.Invalid):
            dp.load_json_text('{"a": 1, "a": 2}')

    def test_nan_rejected(self):
        with self.assertRaises(dp.Invalid):
            dp.load_json_text('{"a": NaN}')

    def test_unknown_key_rejected(self):
        data = self.load()
        data["providers"][0]["extra"] = 1
        self.assertInvalid(data, "onbekende sleutel")

    def test_plain_dns_port_rejected(self):
        data = self.load()
        data["providers"][0]["port"] = 53
        self.assertInvalid(data, "853")

    def test_private_address_rejected(self):
        data = self.load()
        data["providers"][0]["addresses"][0]["address"] = "192.168.1.1"
        self.assertInvalid(data, "geen publiek adres")

    def test_non_canonical_address_rejected(self):
        data = self.load()
        data["providers"][0]["addresses"][2]["address"] = "2001:4860:0::1"
        self.assertInvalid(data, "canonieke")

    def test_verified_without_value_rejected(self):
        data = self.load()
        data["providers"][0]["properties"]["no_ecs"]["value"] = None
        self.assertInvalid(data, "geverifieerde eigenschap")

    def test_missing_property_rejected(self):
        data = self.load()
        del data["providers"][0]["properties"]["no_ecs"]
        self.assertInvalid(data, "ontbrekende sleutel")

    def test_other_probe_name_rejected(self):
        data = self.load()
        data["health"]["signed_probe_name"] = "example.com"
        self.assertInvalid(data, "rootzone")

    def test_unknown_resolver_rejected(self):
        data = self.load()
        data["resolver"]["definitive"] = "dnsmasq"
        self.assertInvalid(data, "resolver.definitive")

    def test_eligibility_reasons(self):
        data = self.load()
        provider = copy.deepcopy(data["providers"][0])
        self.assertEqual(dp.eligibility(provider), [])
        provider["properties"]["no_filtering"]["evidence"] = "official"
        self.assertIn("no_filtering: niet geverifieerd (official)", dp.eligibility(provider))
        provider = copy.deepcopy(data["providers"][0])
        for entry in provider["addresses"]:
            entry["evidence"] = "official"
        self.assertIn("geen geverifieerd adres", dp.eligibility(provider))

    def test_order_validation(self):
        data = self.load()
        with self.assertRaises(dp.Invalid):
            dp.parse_order("alpha,alpha", data)
        with self.assertRaises(dp.Invalid):
            dp.parse_order("alpha,onbekend", data)

    def test_eligible_keeps_priority_and_skips_unsuitable(self):
        code, out, _ = run_cli("eligible", "--order", "delta,beta,alpha,gamma", "--file", FIXTURE)
        self.assertEqual(code, 0)
        result = json.loads(out)
        self.assertEqual(result["eligible"], ["beta", "alpha", "gamma"])
        self.assertEqual(result["rejected"][0]["id"], "delta")
        self.assertIn("no_ecs: voldoet niet", result["rejected"][0]["reasons"])


class Resolved(TempDir):
    def render(self, provider="alpha"):
        return run_cli("render-resolved", "--provider", provider, "--file", FIXTURE)[1]

    def lint(self, text, mode="initial"):
        return dp.lint_resolved(text, mode, dp.load_providers(FIXTURE))

    def test_render_strict(self):
        text = self.render()
        for line in ("DNSOverTLS=yes", "DNSSEC=yes", "FallbackDNS=", "LLMNR=no",
                     "MulticastDNS=no", "Domains=~."):
            self.assertIn(line + "\n", text)
        self.assertIn("DNS=11.0.0.1#dot.alpha.example.net 11.0.0.2#dot.alpha.example.net "
                      "2001:4860::1#dot.alpha.example.net\n", text)
        self.assertEqual(self.lint(text), [])

    def test_only_verified_addresses_rendered(self):
        text = self.render("beta")
        self.assertIn("DNS=11.0.1.1#dot.beta.example.net\n", text)
        self.assertNotIn("2001:4860::2", text)

    def test_none_renders_no_upstream(self):
        code, text, _ = run_cli("render-resolved", "--none", "--file", FIXTURE)
        self.assertEqual(code, 0)
        self.assertIn("DNS=\n", text)
        self.assertEqual(self.lint(text), [])

    def test_lint_rejects_weakening(self):
        base = self.render()
        cases = {
            "DNSOverTLS=opportunistic": ("DNSOverTLS=yes", "DNSOverTLS=opportunistic"),
            "DNSOverTLS=no": ("DNSOverTLS=yes", "DNSOverTLS=no"),
            "DNSSEC=allow-downgrade": ("DNSSEC=yes", "DNSSEC=allow-downgrade"),
            "DNSSEC=no": ("DNSSEC=yes", "DNSSEC=no"),
            "FallbackDNS": ("FallbackDNS=", "FallbackDNS=1.1.1.1"),
            "LLMNR": ("LLMNR=no", "LLMNR=yes"),
            "MulticastDNS": ("MulticastDNS=no", "MulticastDNS=resolve"),
            "zonder naam": ("11.0.0.1#dot.alpha.example.net", "11.0.0.1"),
            "verkeerde naam": ("11.0.0.1#dot.alpha.example.net", "11.0.0.1#evil.example.net"),
            "onbekend adres": ("11.0.0.1#dot.alpha.example.net", "11.9.9.9#dot.alpha.example.net"),
            "plaintext poort 53": ("11.0.0.1#dot.alpha.example.net", "11.0.0.1:53"),
            "ongeverifieerd adres": ("11.0.0.2#dot.alpha.example.net", "2001:4860::2#dot.beta.example.net"),
            "twee providers": ("11.0.0.2#dot.alpha.example.net", "11.0.1.1#dot.beta.example.net"),
        }
        for label, (old, new) in cases.items():
            with self.subTest(label):
                self.assertIn(old, base)
                self.assertNotEqual(self.lint(base.replace(old, new, 1)), [], label)

    def test_lint_rejects_unknown_key_and_missing_key(self):
        base = self.render()
        self.assertNotEqual(self.lint(base + "Cache=no-negative\n"), [])
        self.assertNotEqual(self.lint(base.replace("LLMNR=no\n", "")), [])

    def test_lint_rejects_ineligible_provider(self):
        text = self.render().replace("11.0.0.1#dot.alpha.example.net", "11.0.3.1#dot.delta.example.net")
        self.assertNotEqual(self.lint(text), [])

    def test_stub_mode(self):
        text = run_cli("render-resolved-stub")[1]
        self.assertEqual(self.lint(text, "stub"), [])
        self.assertNotEqual(self.lint(text.replace("DNS=127.0.0.1", "DNS=9.9.9.10"), "stub"), [])
        self.assertNotEqual(self.lint(text.replace("DNSSEC=yes", "DNSSEC=no"), "stub"), [])
        # Stubmodus is nooit geldig als initiele modus (geen DoT).
        self.assertNotEqual(self.lint(text, "initial"), [])

    def test_lint_cli_exitcode(self):
        good = self.write("good.conf", self.render())
        bad = self.write("bad.conf", self.render().replace("DNSOverTLS=yes", "DNSOverTLS=opportunistic"))
        self.assertEqual(run_cli("lint-resolved", "--mode", "initial", "--file", FIXTURE, good)[0], 0)
        self.assertEqual(run_cli("lint-resolved", "--mode", "initial", "--file", FIXTURE, bad)[0], 1)

    def test_nm_and_networkd(self):
        nm = run_cli("render-nm")[1]
        self.assertIn("dns=none\n", nm)
        self.assertIn("rc-manager=unmanaged\n", nm)
        networkd = run_cli("render-networkd")[1]
        self.assertEqual(networkd.count("UseDNS=no\n"), 3)
        for section in ("[DHCPv4]", "[DHCPv6]", "[IPv6AcceptRA]"):
            self.assertIn(section, networkd)
        self.assertIn("LLMNR=no\n", networkd)


class Unbound(unittest.TestCase):
    def render(self):
        return run_cli("render-unbound", "--provider", "alpha", "--file", FIXTURE)[1]

    def lint(self, text):
        return dp.lint_unbound(text, dp.load_providers(FIXTURE))

    def test_render_valid(self):
        text = self.render()
        self.assertEqual(self.lint(text), [])
        self.assertIn("forward-addr: 11.0.0.1@853#dot.alpha.example.net", text)
        self.assertIn("forward-first: no", text)
        self.assertIn("log-queries: no", text)

    def test_lint_rejects_weakening(self):
        base = self.render()
        cases = {
            "zonder naam": ("11.0.0.1@853#dot.alpha.example.net", "11.0.0.1@853"),
            "poort 53": ("11.0.0.1@853#dot.alpha.example.net", "11.0.0.1@53#dot.alpha.example.net"),
            "forward-first": ("forward-first: no", "forward-first: yes"),
            "geen TLS": ("forward-tls-upstream: yes", "forward-tls-upstream: no"),
            "geen CA": ('    tls-cert-bundle: "/etc/ssl/certs/ca-certificates.crt"\n', ""),
            "permissive": ("val-permissive-mode: no", "val-permissive-mode: yes"),
            "querylog": ("log-queries: no", "log-queries: yes"),
            "override-date": ("verbosity: 0", "verbosity: 0\n    val-override-date: -1"),
            "ECS": ("verbosity: 0", "verbosity: 0\n    send-client-subnet: 0.0.0.0/0"),
            "subnetcache": ("verbosity: 0", 'verbosity: 0\n    module-config: "subnetcache validator iterator"'),
            "domain-insecure": ("verbosity: 0", 'verbosity: 0\n    domain-insecure: "example.org"'),
            "forward-host": ("forward-first: no", "forward-first: no\n    forward-host: dot.alpha.example.net"),
        }
        for label, (old, new) in cases.items():
            with self.subTest(label):
                self.assertIn(old, base)
                self.assertNotEqual(self.lint(base.replace(old, new, 1)), [], label)


class Hysteresis(unittest.TestCase):
    ORDER = ["alpha", "beta", "gamma"]

    def run_rounds(self, rounds, state=None, failover=3, failback=5):
        state = state or dp.empty_state()
        actions = []
        for results in rounds:
            out = dp.decide(state, results, self.ORDER, failover, failback)
            actions.append((out["action"], out["target"]))
            state = out["state"]
        return actions, state

    @staticmethod
    def up(*ids):
        return {pid: pid in ids for pid in Hysteresis.ORDER}

    def test_initial_selection_highest_priority(self):
        actions, state = self.run_rounds([self.up("beta", "gamma")])
        self.assertEqual(actions, [("switch", "beta")])
        self.assertEqual(state["active"], "beta")

    def test_failover_after_three_failures_not_two(self):
        start = dict(dp.empty_state(), active="alpha")
        actions, state = self.run_rounds([self.up("beta")] * 2, start)
        self.assertEqual([a for a, _ in actions], ["keep", "keep"])
        actions, state = self.run_rounds([self.up("beta")], state)
        self.assertEqual(actions, [("switch", "beta")])

    def test_failback_after_five_successes_not_four(self):
        start = dict(dp.empty_state(), active="beta")
        actions, state = self.run_rounds([self.up("alpha", "beta")] * 4, start)
        self.assertTrue(all(a == "keep" for a, _ in actions))
        self.assertEqual(state["counters"]["alpha"]["successes"], 4)
        actions, state = self.run_rounds([self.up("alpha", "beta")], state)
        self.assertEqual(actions, [("switch", "alpha")])

    def test_failback_to_highest_available(self):
        start = dict(dp.empty_state(), active="gamma")
        actions, _ = self.run_rounds([self.up("alpha", "beta", "gamma")] * 5, start)
        self.assertEqual(actions[-1], ("switch", "alpha"))

    def test_flapping_does_not_switch(self):
        start = dict(dp.empty_state(), active="beta")
        rounds = [self.up("alpha", "beta"), self.up("beta")] * 10
        actions, state = self.run_rounds(rounds, start)
        self.assertTrue(all(a == "keep" for a, _ in actions))
        self.assertEqual(state["active"], "beta")

    def test_flapping_active_does_not_fail_over(self):
        start = dict(dp.empty_state(), active="alpha")
        rounds = [self.up("beta"), self.up("beta"), self.up("alpha", "beta")] * 5
        actions, _ = self.run_rounds(rounds, start)
        self.assertTrue(all(a == "keep" for a, _ in actions))

    def test_total_outage_keeps_configuration(self):
        start = dict(dp.empty_state(), active="alpha")
        actions, state = self.run_rounds([self.up()] * 4, start)
        self.assertEqual(actions[:2], [("keep", "alpha"), ("keep", "alpha")])
        self.assertEqual(actions[2:], [("outage", "alpha"), ("outage", "alpha")])
        self.assertEqual(state["active"], "alpha")
        self.assertTrue(state["outage"])

    def test_recovery_after_outage(self):
        start = dict(dp.empty_state(), active="alpha")
        _, state = self.run_rounds([self.up()] * 3, start)
        actions, state = self.run_rounds([self.up("gamma")], state)
        self.assertEqual(actions, [("switch", "gamma")])
        self.assertFalse(state["outage"])

    def test_no_provider_at_start_is_outage(self):
        actions, state = self.run_rounds([self.up()])
        self.assertEqual(actions, [("outage", None)])
        self.assertIsNone(state["active"])

    def test_active_no_longer_approved(self):
        start = dict(dp.empty_state(), active="delta")
        out = dp.decide(start, self.up("gamma"), self.ORDER, 3, 5)
        self.assertEqual((out["action"], out["target"]), ("switch", "gamma"))

    def test_cli_and_state_roundtrip(self):
        tmp = tempfile.mkdtemp()
        try:
            state = os.path.join(tmp, "state.json")
            results = os.path.join(tmp, "results.json")
            with open(results, "w", encoding="utf-8") as handle:
                json.dump({"alpha": True, "beta": True}, handle)
            code, out, _ = run_cli("decide", "--state", state, "--results", results,
                                   "--order", "alpha,beta", "--failover", "3",
                                   "--failback", "5", "--file", FIXTURE)
            self.assertEqual(code, 0)
            decision = json.loads(out)
            self.assertEqual(decision["action"], "switch")
            code, _, _ = run_cli("state-write", state, "--file", FIXTURE,
                                 stdin=json.dumps(decision["state"]))
            self.assertEqual(code, 0)
            self.assertEqual(stat.S_IMODE(os.stat(state).st_mode), 0o600)
            code, out, _ = run_cli("decide", "--state", state, "--results", results,
                                   "--order", "alpha,beta", "--failover", "3",
                                   "--failback", "5", "--file", FIXTURE)
            self.assertEqual(json.loads(out)["action"], "keep")
            bad = json.dumps({"schema_version": 1, "active": "onbekend", "counters": {}, "outage": False})
            self.assertEqual(run_cli("state-write", state, "--file", FIXTURE, stdin=bad)[0], 2)
            self.assertEqual(run_cli("decide", "--state", state, "--results", results,
                                     "--order", "alpha,beta", "--failover", "0",
                                     "--failback", "5", "--file", FIXTURE)[0], 2)
        finally:
            shutil.rmtree(tmp)


class RuntimeChecks(unittest.TestCase):
    def test_links(self):
        good = "Global: 11.0.0.1#dot.alpha.example.net\nLink 2 (eth0):\nLink 3 (wlan0):\n"
        self.assertEqual(dp.check_links(good), [])
        bad = good + "Link 4 (enp0s1): 192.168.1.1\n"
        self.assertEqual(len(dp.check_links(bad)), 1)

    def test_query(self):
        ok = ". IN SOA a.root-servers.net. ...\n\n-- Information acquired via protocol DNS in 20ms.\n-- Data is authenticated: yes; Data was acquired via local or encrypted transport: yes\n"
        self.assertEqual(dp.check_query(ok, "authenticated"), [])
        unauth = ok.replace("authenticated: yes", "authenticated: no")
        self.assertNotEqual(dp.check_query(unauth, "authenticated"), [])
        bogus = "bogus.example.net: resolve call failed: DNSSEC validation failed: signature-expired\n"
        self.assertEqual(dp.check_query(bogus, "failed"), [])
        self.assertNotEqual(dp.check_query(ok, "failed"), [])


class WireFormat(unittest.TestCase):
    def answer(self, qid, flags=0x8180, rcode=0, an=1, question=b"\x00\x00\x06\x00\x01"):
        return struct.pack("!HHHHHH", qid, flags | rcode, 1, an, 0, 0) + question

    def test_query_has_do_bit_and_root_soa(self):
        query = dp.build_query(0x1234)
        self.assertEqual(query[:2], b"\x12\x34")
        self.assertEqual(query[12:17], b"\x00\x00\x06\x00\x01")
        self.assertEqual(struct.unpack("!I", query[22:26])[0] & 0x8000, 0x8000)

    def test_parse(self):
        self.assertEqual(dp.parse_response(7, self.answer(7)), {"authenticated_upstream": False})
        self.assertTrue(dp.parse_response(7, self.answer(7, flags=0x81A0))["authenticated_upstream"])
        for bad in (self.answer(8), self.answer(7, rcode=2), self.answer(7, an=0),
                    self.answer(7, flags=0x0100), self.answer(7, flags=0x8380),
                    self.answer(7, question=b"\x00\x00\x01\x00\x01"), b"\x00"):
            with self.assertRaises(dp.Invalid):
                dp.parse_response(7, bad)


@unittest.skipUnless(shutil.which("openssl"), "openssl ontbreekt")
class DotProbe(TempDir):
    """Echte TLS tegen een lokale server: certificaat- en naamcontrole en DNS-antwoord."""

    def setUp(self):
        super().setUp()
        self.ca_key = os.path.join(self.tmp, "ca.key")
        self.ca_crt = os.path.join(self.tmp, "ca.crt")
        self.key = os.path.join(self.tmp, "srv.key")
        self.csr = os.path.join(self.tmp, "srv.csr")
        self.crt = os.path.join(self.tmp, "srv.crt")
        ext = self.write("ext.cnf", "subjectAltName=DNS:dot.alpha.example.net\n"
                         "basicConstraints=critical,CA:FALSE\n"
                         "keyUsage=critical,digitalSignature,keyEncipherment\n"
                         "extendedKeyUsage=serverAuth\n"
                         "authorityKeyIdentifier=keyid\n"
                         "subjectKeyIdentifier=hash\n")
        quiet = {"stdout": subprocess.DEVNULL, "stderr": subprocess.DEVNULL, "check": True}
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
                        "-subj", "/CN=Primous test CA",
                        "-addext", "basicConstraints=critical,CA:TRUE",
                        "-addext", "keyUsage=critical,keyCertSign,cRLSign", "-keyout", self.ca_key, "-out", self.ca_crt],
                       **quiet)
        subprocess.run(["openssl", "req", "-newkey", "rsa:2048", "-nodes", "-subj",
                        "/CN=dot.alpha.example.net", "-keyout", self.key, "-out", self.csr], **quiet)
        subprocess.run(["openssl", "x509", "-req", "-in", self.csr, "-CA", self.ca_crt,
                        "-CAkey", self.ca_key, "-CAcreateserial", "-days", "2", "-extfile", ext,
                        "-out", self.crt], **quiet)

    def serve(self, reply):
        server_ctx = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
        server_ctx.load_cert_chain(self.crt, self.key)
        listener = socket.socket()
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        self.addCleanup(listener.close)

        def handle():
            try:
                conn, _ = listener.accept()
                with server_ctx.wrap_socket(conn, server_side=True) as tls:
                    (length,) = struct.unpack("!H", tls.recv(2))
                    query = b""
                    while len(query) < length:
                        query += tls.recv(length - len(query))
                    answer = reply(query)
                    tls.sendall(struct.pack("!H", len(answer)) + answer)
            except (OSError, ssl.SSLError):
                pass

        thread = threading.Thread(target=handle, daemon=True)
        thread.start()
        self.addCleanup(thread.join, 5)
        return listener.getsockname()[1]

    @staticmethod
    def good_reply(query, rcode=0, id_delta=0):
        qid = (struct.unpack("!H", query[:2])[0] + id_delta) % 65536
        return struct.pack("!HHHHHH", qid, 0x81A0 | rcode, 1, 1, 0, 0) + query[12:17]

    def client(self):
        ctx = ssl.create_default_context(cafile=self.ca_crt)
        return ctx

    def test_valid_certificate_and_answer(self):
        port = self.serve(self.good_reply)
        result = dp.dot_probe("127.0.0.1", "dot.alpha.example.net", 5, self.client(), port)
        self.assertTrue(result["authenticated_upstream"])

    def test_untrusted_certificate_rejected(self):
        port = self.serve(self.good_reply)
        with self.assertRaises(ssl.SSLCertVerificationError):
            dp.dot_probe("127.0.0.1", "dot.alpha.example.net", 5, ssl.create_default_context(), port)

    def test_wrong_name_rejected(self):
        port = self.serve(self.good_reply)
        with self.assertRaises(ssl.SSLCertVerificationError):
            dp.dot_probe("127.0.0.1", "dot.beta.example.net", 5, self.client(), port)

    def test_context_without_verification_refused(self):
        ctx = self.client()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        with self.assertRaises(dp.Invalid):
            dp.dot_probe("127.0.0.1", "dot.alpha.example.net", 5, ctx, 9)

    def test_servfail_is_failure(self):
        port = self.serve(lambda q: self.good_reply(q, rcode=2))
        with self.assertRaises(dp.Invalid):
            dp.dot_probe("127.0.0.1", "dot.alpha.example.net", 5, self.client(), port)

    def test_spoofed_id_is_failure(self):
        port = self.serve(lambda q: self.good_reply(q, id_delta=1))
        with self.assertRaises(dp.Invalid):
            dp.dot_probe("127.0.0.1", "dot.alpha.example.net", 5, self.client(), port)


if __name__ == "__main__":
    unittest.main(verbosity=1)
