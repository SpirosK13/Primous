#!/usr/bin/env python3
"""Testdouble voor lib/py/report.py (#11): legt `check`-aanroepen vast in
$PRIMOUS_TEST_ROOT/checks.log (een regel per controle, tab-gescheiden)."""

import os
import sys

args = sys.argv[1:]
if not args or args[0] != "check":
    sys.exit(2)
fields = {}
rest = []
i = 1
while i < len(args):
    if args[i] in ("--module", "--id", "--severity"):
        fields[args[i][2:]] = args[i + 1]
        i += 2
    elif args[i] in ("--ok", "--fail"):
        fields["result"] = args[i][2:]
        i += 1
    else:
        rest.append(args[i])
        i += 1
with open(os.path.join(os.environ["PRIMOUS_TEST_ROOT"], "checks.log"), "a", encoding="utf-8") as log:
    log.write("\t".join([fields.get("module", ""), fields.get("id", ""), fields.get("severity", ""),
                         fields.get("result", ""), " ".join(rest)]) + "\n")
