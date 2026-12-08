#!/usr/bin/env python3
"""Testdubbel voor lib/py/report.py (#11): schrijft iedere aanroep als regel weg.

Alleen voor tests; de tests plaatsen dit bestand in een tijdelijke PRIMOUS_ROOT.
"""

import os
import sys

with open(os.environ["REPORT_LOG"], "a", encoding="utf-8") as handle:
    handle.write("\t".join(sys.argv[1:]) + "\n")
sys.exit(int(os.environ.get("REPORT_EXIT", "0")))
