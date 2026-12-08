#!/usr/bin/env python3
"""Testdubbel voor lib/py/report.py (#11): schrijft iedere aanroep als regel weg.

Alleen voor tests; de tests plaatsen dit bestand in een tijdelijke PRIMOUS_ROOT.
"""

import os
import re
import sys

# Zelfde ID-regel als lib/py/report.py (#11): kleine letters, cijfers en _.
ARGS = sys.argv[1:]
for flag in ("--module", "--id"):
    if flag in ARGS:
        value = ARGS[ARGS.index(flag) + 1]
        if not re.match(r"^[a-z0-9_]{1,64}$", value):
            print(f"report-testdubbel: ongeldige {flag} {value!r}", file=sys.stderr)
            sys.exit(2)

with open(os.environ["REPORT_LOG"], "a", encoding="utf-8") as handle:
    handle.write("\t".join(sys.argv[1:]) + "\n")
sys.exit(int(os.environ.get("REPORT_EXIT", "0")))
