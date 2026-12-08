#!/usr/bin/env python3
"""Testfixture: maakt een XCCDF-resultaatbestand uit usg-results.xml.in.

Alleen voor tests (tests/mocks/usg en tests/cis.bats). Uitvoeren met ``python3 -I``.

    render_results.py UIT [--host NAAM] [--start TIJD] [--end TIJD] [--profile ID]
                          [--set REGEL=UITSLAG]... [--all UITSLAG] [--drop REGEL]...
                          [--truncate BYTES] [--doctype] [--two-testresults]
                          [--no-target] [--tailoring]

REGEL is de korte regelnaam (zonder 'xccdf_org.ssgproject.content_rule_'). Standaard:
hostnaam van dit systeem, start- en eindtijd nu (UTC) en het profiel
cis_level1_workstation. Het bestand krijgt modus 0600.
"""

import argparse
import datetime
import os
import re
import socket

TEMPLATE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "usg-results.xml.in")
PREFIX = "xccdf_org.ssgproject.content_rule_"


def main():
    p = argparse.ArgumentParser()
    p.add_argument("out")
    now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S+00:00")
    p.add_argument("--host", default=socket.gethostname())
    p.add_argument("--start", default=now)
    p.add_argument("--end", default=now)
    p.add_argument("--profile", default="xccdf_org.ssgproject.content_profile_cis_level1_workstation")
    p.add_argument("--set", action="append", default=[])
    p.add_argument("--all")
    p.add_argument("--drop", action="append", default=[])
    p.add_argument("--truncate", type=int)
    p.add_argument("--doctype", action="store_true")
    p.add_argument("--two-testresults", action="store_true")
    p.add_argument("--no-target", action="store_true")
    p.add_argument("--tailoring", action="store_true")
    a = p.parse_args()

    with open(TEMPLATE, encoding="utf-8") as fh:
        xml = fh.read()
    for key, value in (("@HOST@", a.host), ("@START@", a.start), ("@END@", a.end), ("@PROFILE@", a.profile)):
        xml = xml.replace(key, value)

    def set_result(rule, result):
        pattern = rf'(<rule-result idref="{re.escape(PREFIX + rule)}"[^>]*><result>)[a-z]+(</result>)'
        return re.subn(pattern, rf"\g<1>{result}\g<2>", xml)

    if a.all:
        xml = re.sub(r"(<rule-result idref=\"[^\"]*\"[^>]*><result>)(?!notselected)[a-z]+(</result>)",
                     rf"\g<1>{a.all}\g<2>", xml)
    for item in a.set:
        rule, result = item.split("=", 1)
        xml, n = set_result(rule, result)
        if n != 1:
            raise SystemExit(f"onbekende regel {rule}")
    for rule in a.drop:
        xml, n = re.subn(rf'\s*<rule-result idref="{re.escape(PREFIX + rule)}".*?</rule-result>', "", xml)
        if n != 1:
            raise SystemExit(f"onbekende regel {rule}")
    if a.no_target:
        xml = re.sub(r"\s*<target>.*?</target>", "", xml)
    if a.tailoring:
        xml = xml.replace("<title>OSCAP Scan Result</title>",
                          '<title>OSCAP Scan Result</title>\n    <tailoring-file href="/etc/usg/default-tailoring.xml"/>')
    if a.two_testresults:
        start = xml.index("  <TestResult")
        end = xml.index("</TestResult>") + len("</TestResult>\n")
        xml = xml[:end] + xml[start:end] + xml[end:]
    if a.doctype:
        xml = xml.replace("<Benchmark ", '<!DOCTYPE b [<!ENTITY x "x">]>\n<Benchmark ', 1)
    data = xml.encode("utf-8")
    if a.truncate is not None:
        data = data[: a.truncate]
    fd = os.open(a.out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "wb") as fh:
        fh.write(data)
    os.chmod(a.out, 0o600)


if __name__ == "__main__":
    main()
