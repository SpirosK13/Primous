#!/usr/bin/env python3
"""Testdouble voor lib/py/report.py (#11): legt `check`- en `clock`-aanroepen vast in
$PRIMOUS_TEST_ROOT/report.log (een regel per aanroep, tab-gescheiden)."""

import os
import sys

args = sys.argv[1:]
if not args or args[0] not in ("check", "clock"):
    sys.exit(2)
with open(os.path.join(os.environ["PRIMOUS_TEST_ROOT"], "report.log"), "a", encoding="utf-8") as log:
    log.write("\t".join(args) + "\n")
