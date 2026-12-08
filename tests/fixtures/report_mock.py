#!/usr/bin/env python3
"""Nep-lib/py/report.py (#11) voor tests/reboot.bats; alleen in een kopie van de boom.

Legt iedere aanroep vast in $MOCK_LOG als 'report <argumenten>' (bij 'section' ook de
stdin-inhoud in $MOCK_STATE/report_section). 'path --work' wijst naar een bestand in de
testmap; bestaat dat niet, dan geldt het rapport als niet geïnitialiseerd.
Toestand in $MOCK_STATE: report_refuse_status ('status' geweigerd, code 1).
"""

import os
import sys

args = sys.argv[1:]
state = os.environ["MOCK_STATE"]
if args[:2] == ["path", "--work"]:
    print(os.path.join(os.environ["PRIMOUS_TEST_ROOT"], "var/lib/primous/runs/test/report.json"))
    sys.exit(0)
with open(os.environ["MOCK_LOG"], "a", encoding="utf-8") as fh:
    fh.write("report " + " ".join(args) + "\n")
if args and args[0] == "section":
    with open(os.path.join(state, "report_section"), "w", encoding="utf-8") as fh:
        fh.write(sys.stdin.read())
if args and args[0] == "status" and os.path.exists(os.path.join(state, "report_refuse_status")):
    print("report.py: geweigerd", file=sys.stderr)
    sys.exit(1)
sys.exit(0)
