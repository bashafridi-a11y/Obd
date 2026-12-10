#!/usr/bin/env python3
"""Builds the app's bundled trouble-code tables from open-licence sources.

    python3 tools/import_dtc.py \
        --obdex DIR        # clone of github.com/foerbsnavi/OBDex (data: CC0-1.0)
        --dtcdb FILE       # data/dtc_codes.db from github.com/Wal33D/dtc-database (MIT)
        --mytrile FILE     # obd-trouble-codes.csv from github.com/mytrile/obd-trouble-codes (MIT)
        --out Sources/OBDKit/Resources

Writes:
  Profiles/dtc/generic-obdex.json       titles for every generic SAE J2012 code (priority 30)
  Profiles/dtc/generic-mytrile.json     older generic list, used only where nothing else has the code (priority 5)
  Profiles/dtc/make-<make>.json         manufacturer-specific meanings from dtc-database (used only for that make)
  DTCDetails/obdex.json                 description, likely causes, symptoms and repair notes per code (English)
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import re
import sqlite3
import sys
from typing import Any, Dict

import yaml

OBDEX = "OBDex (github.com/foerbsnavi/OBDex), CC0-1.0"
DTCDB = "dtc-database (github.com/Wal33D/dtc-database), MIT"
MYTRILE = "obd-trouble-codes (github.com/mytrile/obd-trouble-codes), MIT"

# dtc-database manufacturer names -> how the app names the make (matched case-insensitively).
MAKE_ALIASES = {"CHEVY": "chevrolet", "GM": "gm", "MERCEDES": "mercedes-benz", "VOLKSWAGEN": "volkswagen"}
CODE = re.compile(r"^[PBCU][0-9A-F]{4}$")


def write(path: str, obj: Any, compact: bool = False) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as fh:
        if compact:
            json.dump(obj, fh, ensure_ascii=False, separators=(",", ":"), sort_keys=True)
        else:
            json.dump(obj, fh, ensure_ascii=False, indent=1, sort_keys=True)


def obdex(root: str, out: str) -> None:
    titles: Dict[str, str] = {}
    details: Dict[str, Any] = {}
    for path in sorted(glob.glob(os.path.join(root, "data", "generic", "*.yaml"))):
        with open(path) as fh:
            for e in yaml.safe_load(fh) or []:
                code = str(e.get("code", "")).upper()
                title = (e.get("title") or {}).get("en")
                if not CODE.match(code) or not title:
                    continue
                titles[code] = title
                d: Dict[str, Any] = {}
                desc = (e.get("description") or {}).get("en")
                if desc:
                    d["d"] = desc.strip()
                causes = [[c.get("likelihood", ""), c["label"]["en"]] for c in e.get("common_causes") or []
                          if (c.get("label") or {}).get("en")]
                if causes:
                    d["c"] = causes
                symptoms = [s["en"] for s in e.get("symptoms") or [] if isinstance(s, dict) and s.get("en")]
                if symptoms:
                    d["s"] = symptoms
                rep = e.get("repair") or {}
                r = {}
                if rep.get("difficulty"):
                    r["level"] = rep["difficulty"]
                if "diy_possible" in rep:
                    r["diy"] = bool(rep["diy_possible"])
                if rep.get("estimated_cost_eur"):
                    r["eur"] = rep["estimated_cost_eur"]
                if rep.get("estimated_hours"):
                    r["hours"] = rep["estimated_hours"]
                if r:
                    d["r"] = r
                flags = [k for k, v in (e.get("flags") or {}).items() if v is True]
                if flags:
                    d["f"] = flags
                if e.get("related_codes"):
                    d["rel"] = [str(c) for c in e["related_codes"]]
                details[code] = d
    write(os.path.join(out, "Profiles", "dtc", "generic-obdex.json"),
          {"source": OBDEX, "priority": 30, "codes": titles})
    write(os.path.join(out, "DTCDetails", "obdex.json"), {"source": OBDEX, "codes": details}, compact=True)
    print(f"OBDex: {len(titles)} titles, {len(details)} detail entries")


def dtcdb(db: str, out: str) -> None:
    con = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
    rows = con.execute("SELECT code, manufacturer, description FROM dtc_definitions "
                       "WHERE locale='en' AND manufacturer NOT IN ('GENERIC','OTHER')")
    per: Dict[str, Dict[str, str]] = {}
    for code, make, desc in rows:
        code = code.upper().strip()
        if CODE.match(code) and desc and desc.strip():
            per.setdefault(make, {})[code] = desc.strip()
    for old in glob.glob(os.path.join(out, "Profiles", "dtc", "make-*.json")):
        os.remove(old)
    for make, codes in sorted(per.items()):
        name = MAKE_ALIASES.get(make, make.lower())
        write(os.path.join(out, "Profiles", "dtc", f"make-{re.sub(r'[^a-z0-9]+', '-', name)}.json"),
              {"source": DTCDB, "make": name, "priority": 50, "codes": codes})
    print(f"dtc-database: {sum(len(c) for c in per.values())} codes for {len(per)} makes")


def mytrile(path: str, out: str) -> None:
    import csv
    codes = {}
    with open(path, newline="") as fh:
        for row in csv.reader(fh):  # "P0100","Mass or Volume Air Flow Circuit Malfunction" (no header row)
            if len(row) >= 2 and CODE.match(row[0].strip().upper()) and row[1].strip():
                codes[row[0].strip().upper()] = row[1].strip()
    write(os.path.join(out, "Profiles", "dtc", "generic-mytrile.json"),
          {"source": MYTRILE, "priority": 5, "codes": codes})
    print(f"obd-trouble-codes: {len(codes)} codes")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--obdex")
    ap.add_argument("--dtcdb")
    ap.add_argument("--mytrile")
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    if a.obdex:
        obdex(a.obdex, a.out)
    if a.dtcdb:
        dtcdb(a.dtcdb, a.out)
    if a.mytrile:
        mytrile(a.mytrile, a.out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
