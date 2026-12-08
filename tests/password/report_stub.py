#!/usr/bin/env python3
"""Testdouble (alleen voor tests/password.bats) voor lib/py/report.py (#11).

Schrijft iedere aanroep als JSON-regel naar $PRIMOUS_TEST_REPORT_LOG. Exitcode uit
$PRIMOUS_TEST_REPORT_RC (standaard 0) voor foutinjectie.
"""

import json
import os
import sys

with open(os.environ["PRIMOUS_TEST_REPORT_LOG"], "a", encoding="utf-8") as handle:
    handle.write(json.dumps(sys.argv[1:]) + "\n")
sys.exit(int(os.environ.get("PRIMOUS_TEST_REPORT_RC", "0")))
