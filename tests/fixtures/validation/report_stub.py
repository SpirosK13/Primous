#!/usr/bin/env python3
"""Testdubbel voor lib/py/report.py (#11) in de tests van de eindvalidatie (#23).

Legt iedere aanroep vast als JSON-regel in $REPORT_LOG; bij 'section' wordt stdin
strikt als JSON-object gelezen en meegelogd. Met REPORT_STUB_REFUSE=<subcommando>
weigert dat subcommando (exitcode 1). Alleen voor tests.
"""

import json
import os
import sys


def main():
    argv = sys.argv[1:]
    entry = {"argv": argv}
    if argv[:1] == ["section"]:
        data = json.loads(sys.stdin.read())
        if not isinstance(data, dict):
            return 1
        entry["section"] = data
    with open(os.environ["REPORT_LOG"], "a", encoding="utf-8") as handle:
        handle.write(json.dumps(entry, ensure_ascii=True) + "\n")
    return 1 if argv[:1] == [os.environ.get("REPORT_STUB_REFUSE")] else 0


if __name__ == "__main__":
    sys.exit(main())
