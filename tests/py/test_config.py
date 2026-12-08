#!/usr/bin/env python3
"""Eenheidstests voor lib/py/config.py (issue #14): migraties, eigenaarcontrole
en de afscherming van de testcontext. Uitvoeren met ``python3 -I`` als gewone
gebruiker; tests/config.bats roept dit bestand aan.

Alles gebeurt in tijdelijke mappen; er worden geen systeembestanden gelezen
of gewijzigd behalve het centrale beleid in deze repository.
"""

import io
import json
import os
import shutil
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

HERE = os.path.dirname(os.path.realpath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, os.path.join(REPO, "lib", "py"))

import config  # noqa: E402  (pad hierboven bewust gezet; -I negeert de scriptmap)

POLICY = os.path.join(REPO, "policy")


def write_json(path, data, mode=0o600):
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(data, handle)
    os.chmod(path, mode)


class Sandbox(unittest.TestCase):
    """Tijdelijke testmap met PRIMOUS_TEST_ROOT en een kopie van het beleid."""

    def setUp(self):
        if os.geteuid() == 0:
            self.skipTest("draai als niet-root (PRIMOUS_TEST_ROOT wordt bij root geweigerd)")
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp)
        self.root = os.path.join(self.tmp, "root")
        os.makedirs(os.path.join(self.root, "etc", "primous"))
        os.chmod(self.root, 0o755)
        os.chmod(os.path.join(self.root, "etc"), 0o755)
        os.chmod(os.path.join(self.root, "etc", "primous"), 0o700)
        self.local = os.path.join(self.root, "etc", "primous", "bootstrap.json")
        patcher = mock.patch.dict(os.environ, {"PRIMOUS_TEST_ROOT": self.root})
        patcher.start()
        self.addCleanup(patcher.stop)
        self.policy_dir = os.path.join(self.tmp, "policy")
        shutil.copytree(POLICY, self.policy_dir)

    def load(self, name):
        with open(os.path.join(self.policy_dir, name), encoding="utf-8") as handle:
            return json.load(handle)

    def save(self, name, data):
        write_json(os.path.join(self.policy_dir, name), data, mode=0o644)

    def bump_schema(self, version, rename_regional_to=None):
        """Maakt een testschema met een hogere versie; optioneel een hernoemd veld."""
        schema = self.load("bootstrap.schema.json")
        defaults = self.load("defaults.json")
        schema["schema_version"] = version
        defaults["schema_version"] = version
        if rename_regional_to:
            props = schema["root"]["properties"]["locale"]["properties"]
            props[rename_regional_to] = props.pop("regional")
            defaults["locale"][rename_regional_to] = defaults["locale"].pop("regional")
        self.save("bootstrap.schema.json", schema)
        self.save("defaults.json", defaults)
        return config.Policy(self.policy_dir)


def migrate_1_to_2(doc):
    """Voorbeeldmigratie: locale.regional heet in versie 2 locale.formats."""
    locale = doc.get("locale", {})
    if "regional" in locale:
        locale["formats"] = locale.pop("regional")
    doc["schema_version"] = 2
    return doc


def migrate_2_to_3(doc):
    doc["schema_version"] = 3
    return doc


class MigrationTests(Sandbox):
    def test_voorbeeldmigratie_1_naar_2(self):
        policy = self.bump_schema(2, rename_regional_to="formats")
        doc = {"schema_version": 1, "fqdn": "ws01.example.org", "locale": {"regional": "de_DE.UTF-8"}}
        migrated = config.migrate_document(doc, 2, {1: migrate_1_to_2})
        self.assertEqual(migrated["locale"], {"formats": "de_DE.UTF-8"})
        self.assertEqual(doc["schema_version"], 1, "invoer mag niet worden gewijzigd")
        body = policy.check_local(migrated)
        effective = policy.effective(body)
        self.assertEqual(effective["locale"]["formats"], "de_DE.UTF-8")
        self.assertEqual(effective["schema_version"], 2)

    def test_oude_versie_zonder_migratie_geweigerd_door_validatie(self):
        policy = self.bump_schema(2, rename_regional_to="formats")
        with self.assertRaisesRegex(config.ConfigError, "migratie vereist"):
            policy.check_local({"schema_version": 1, "fqdn": "ws01.example.org"})

    def test_keten_van_migraties(self):
        self.bump_schema(3)
        doc = {"schema_version": 1, "fqdn": "ws01.example.org"}
        migrated = config.migrate_document(doc, 3, {1: migrate_1_to_2, 2: migrate_2_to_3})
        self.assertEqual(migrated["schema_version"], 3)

    def test_ontbrekende_stap_geweigerd(self):
        with self.assertRaisesRegex(config.ConfigError, "geen migratie beschikbaar van schemaversie 2"):
            config.migrate_document({"schema_version": 1}, 3, {1: migrate_1_to_2})

    def test_nieuwere_versie_geweigerd(self):
        with self.assertRaisesRegex(config.ConfigError, "nieuwer"):
            config.migrate_document({"schema_version": 4}, 3, {})

    def test_migratie_met_ongeldig_resultaat_geweigerd(self):
        with self.assertRaisesRegex(config.ConfigError, "geen geldig resultaat"):
            config.migrate_document({"schema_version": 1}, 2, {1: lambda d: d})

    def test_migratie_die_verzwakt_wordt_door_validatie_geweigerd(self):
        policy = self.bump_schema(2)

        def weakening(doc):
            doc["schema_version"] = 2
            doc.setdefault("dns", {})["dot"] = False
            return doc

        migrated = config.migrate_document({"schema_version": 1, "fqdn": "a.example.org"}, 2, {1: weakening})
        with self.assertRaisesRegex(config.ConfigError, "afzwakken"):
            policy.check_local(migrated)

    def test_decide_hergebruikt_na_migratie(self):
        policy = self.bump_schema(2, rename_regional_to="formats")
        write_json(self.local, {"schema_version": 1, "fqdn": "ws01.example.org"})
        with mock.patch.dict(config.MIGRATIONS, {1: migrate_1_to_2}):
            action = config.decide(policy, config.Trust(), assume_yes=True, interactive=False)
        self.assertEqual(action, "reuse_migrated")

    def test_productie_heeft_nog_geen_migraties(self):
        self.assertEqual(config.MIGRATIONS, {})
        self.assertEqual(config.Policy().version, 1)


class OwnershipTests(Sandbox):
    def test_verkeerde_eigenaar_geweigerd(self):
        write_json(self.local, {"schema_version": 1, "fqdn": "ws01.example.org"})
        trust = config.Trust()
        trust.uid = os.geteuid() + 1
        with self.assertRaisesRegex(config.ConfigError, "eigenaar uid"):
            config.read_local_file(self.local, trust)

    def test_verkeerde_eigenaar_van_map_geweigerd(self):
        write_json(self.local, {"schema_version": 1})
        trust = config.Trust()
        real_lstat = os.lstat
        primous_dir = os.path.dirname(self.local)

        def fake_lstat(path, *args, **kwargs):
            result = real_lstat(path, *args, **kwargs)
            if path == primous_dir:
                values = list(result)
                values[4] = os.geteuid() + 1  # st_uid
                return os.stat_result(values)
            return result

        with mock.patch.object(config.os, "lstat", fake_lstat):
            with self.assertRaisesRegex(config.ConfigError, "map .* heeft eigenaar uid"):
                config.read_local_file(self.local, trust)

    def test_juiste_eigenaar_en_rechten_toegestaan(self):
        write_json(self.local, {"schema_version": 1}, mode=0o644)
        data = config.read_local_file(self.local, config.Trust())
        self.assertEqual(json.loads(data), {"schema_version": 1})


class TestContextTests(unittest.TestCase):
    def test_testcontext_bij_root_geweigerd(self):
        with mock.patch.dict(os.environ, {"PRIMOUS_TEST_ROOT": "/tmp"}), mock.patch.object(
            config.os, "geteuid", return_value=0
        ):
            with self.assertRaisesRegex(config.ConfigError, "rootuitvoering"):
                config.Trust()

    def test_zonder_testcontext_productiepad_en_root(self):
        env = dict(os.environ)
        env.pop("PRIMOUS_TEST_ROOT", None)
        with mock.patch.dict(os.environ, env, clear=True):
            trust = config.Trust()
        self.assertEqual(trust.uid, 0)
        self.assertIsNone(trust.test_root)
        self.assertEqual(trust.default_local_path(), "/etc/primous/bootstrap.json")
        self.assertEqual(trust.for_path("/etc/primous/bootstrap.json"), (0, "/"))

    def test_main_meldt_fout_met_exitcode_2_en_lege_stdout(self):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            code = config.main(["get", "--", "onbekend.veld"])
        self.assertEqual(code, 2)
        self.assertEqual(out.getvalue(), "")
        self.assertIn("config: FOUT:", err.getvalue())


class ParserTests(unittest.TestCase):
    def test_strikte_json(self):
        bad = [
            b'{"a": 1, "a": 2}',
            b'{"a": NaN}',
            b'{"a": Infinity}',
            b'{"a": -Infinity}',
            b'{"a": 1.5}',
            b'{"a": 1} {"b": 2}',
            b"[1]",
            b'{"a": "\xff"}',
            b'{"password": "x"}',
        ]
        for data in bad:
            with self.subTest(data=data):
                with self.assertRaises(config.ConfigError):
                    config.parse_json(data, 8, "test")

    def test_diepte_telt_geen_haken_in_tekst(self):
        config.parse_json(b'{"a": "[[[[[[[[[[[[[[[[[[[[[[[[[[[["}', 2, "test")
        with self.assertRaisesRegex(config.ConfigError, "dieper genest"):
            config.parse_json(b'{"a": [[[]]]}', 3, "test")

    def test_meldingen_bevatten_geen_stuurtekens(self):
        text = config.q("\x1b[31mrood\n")
        self.assertNotIn("\x1b", text)
        self.assertNotIn("\n", text)


if __name__ == "__main__":
    unittest.main(verbosity=2)
