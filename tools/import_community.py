#!/usr/bin/env python3
"""Builds the app's bundled community PID library from open-licence sources.

Run it from the repository root once the sources have been downloaded:

    python3 tools/import_community.py \
        --obdb DIR          # folder of OBDb `signalsets/v3/default.json` files, saved as <Repo-Name>.json
        --obdb-tests DIR    # optional: OBDb repo clones; their tests/test_cases check every conversion
        --abrp DIR          # clone of github.com/iternio/ev-obd-pids (Apache-2.0)
        --torque-csv DIR    # clone of github.com/peternixon/MG-EV-OBD-PID (Apache-2.0)
        --out Sources/OBDKit/Resources/Community

Output: `index.json` (one row per vehicle) and `vehicles/<id>.json`. Nothing here is
trusted on a car: the app treats every entry as an unverified candidate that learn mode
must read and check against this car before it becomes a gauge.

Licences: OBDb data is CC BY-SA 4.0 (attribution kept on every vehicle file);
ev-obd-pids and MG-EV-OBD-PID are Apache-2.0.

Which requests are left out, and why:
  * OBDb `dbg` entries (raw scans, not decoded signals);
  * requests that need a diagnostic session (`din`/`dout`: 10 03 ...) or CAN extended
    addressing (`eax`): learn mode only sends read services on normal addressing;
  * enumerations (`map`) and fields wider than 32 bits;
  * ABRP/Torque equations that use comparisons or logic (`<`, `==`, `&&` ...).
"""
from __future__ import annotations

import argparse
import csv
import glob
import json
import os
import re
import sys
from typing import Any, Dict, List, Optional, Tuple

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from obdformula import Formula, FormulaError  # noqa: E402

OBDB_SOURCE = "OBDb (github.com/OBDb), CC BY-SA 4.0"
ABRP_SOURCE = "iternio/ev-obd-pids (A Better Routeplanner), Apache-2.0"
TORQUE_SOURCE = "peternixon/MG-EV-OBD-PID, Apache-2.0"

MULTI_WORD_MAKES = ["Mercedes-Benz", "Land-Rover", "Alfa-Romeo", "Maruti-Suzuki", "Aston-Martin",
                    "Rolls-Royce"]
MAKE_NAMES = {"VauxhallOpel": "Vauxhall/Opel", "NissanInfiniti": "Nissan/Infiniti", "INFINITI": "Infiniti",
              "Land-Rover": "Land Rover", "Alfa-Romeo": "Alfa Romeo", "Maruti-Suzuki": "Maruti Suzuki",
              "Mercedes-Benz": "Mercedes-Benz", "Aston-Martin": "Aston Martin", "Rolls-Royce": "Rolls-Royce"}

UNITS = {
    "scalar": None, "unknown": None, "hex": None, None: None,
    "volts": "V", "millivolts": "mV", "celsius": "°C", "fahrenheit": "°F", "percent": "%",
    "offon": None, "onoff": None, "noyes": None, "yesno": None, "degrees": "°",
    "kilometersPerHour": "km/h", "milesPerHour": "mph", "kilometers": "km", "miles": "mi", "rpm": "rpm",
    "newtonMeters": "Nm", "milliseconds": "ms", "seconds": "s", "minutes": "min", "hours": "h",
    "amps": "A", "milliamps": "mA", "bars": "bar", "kilopascal": "kPa", "psi": "psi", "millimeters": "mm",
    "centimeters": "cm", "meters": "m", "kilowattHours": "kWh", "liters": "L", "gallons": "gal",
    "ampereHours": "Ah", "metersPerSecondSquared": "m/s²", "kilowatts": "kW", "watts": "W", "gravity": "g",
    "gramsPerSecond": "g/s", "ohms": "Ω", "milliohms": "mΩ", "kiloohms": "kΩ", "hertz": "Hz",
    "radians": "rad", "kilowattHoursPer100Kilometers": "kWh/100km", "kilowattHoursPer100Miles": "kWh/100mi",
    "gramsPerLiter": "g/L", "litersPerHour": "L/h", "metersPerSecond": "m/s", "milligramsPerStroke": "mg/st",
    "kilogramsPerHour": "kg/h",
}
ABRP_MODEL_NAMES = {
    "bolt17": "Bolt EV (2017–2018)", "bolt19": "Bolt EV (2019 on)", "MachE": "Mustang Mach-E",
    "hkmc2017": "Ioniq / Kona / Niro EV (early)", "hkmc2019": "Kona / Niro EV (2019 on)", "Ioniq5": "Ioniq 5 / EV6 (E-GMP)",
    "ipace2019": "I-Pace (2019)", "ipace2021": "I-Pace (2021 on)", "mazda6e": "6e", "mgzsev": "ZS EV",
    "MiniCooperSE": "Cooper SE", "zoe": "Zoe (2013–2019)", "zoe2": "Zoe (ZE50, 2019 on)",
    "twingo_ze": "Twingo Electric", "eUP": "e-up!", "eGolf": "e-Golf", "MEB": "ID.3 / ID.4 (MEB)",
    "u5": "U5", "eny1": "e:Ny1", "deepal_s05_abrp_submit_candidate - Clean": "S05 (community candidate)",
}
BOOLEAN_UNITS = {"offon", "onoff", "noyes", "yesno"}


# ---------------------------------------------------------------- formula helpers

def num(x: float) -> str:
    """Shortest exact-looking text for a number."""
    if isinstance(x, bool):
        x = int(x)
    if float(x).is_integer() and abs(x) < 1e15:
        return str(int(x))
    text = repr(float(x))
    if "e" in text or "E" in text:  # the formula grammar has no exponent notation
        from decimal import Decimal
        text = format(Decimal(text), "f")
    return text


def byte_ref(i: int) -> str:
    return chr(ord("A") + i) if i < 26 else f"[{i}]"


def chunk_expr(start: int, n: int, little: bool) -> str:
    """Expression for n bytes starting at `start` as one integer."""
    if n == 1:
        return byte_ref(start)
    if not little:
        return {2: f"u16({start})", 3: f"u24({start})", 4: f"u32({start})"}[n]
    if n == 2:
        return f"u16le({start})"
    return "(" + "+".join(byte_ref(start + k) + ("" if k == 0 else f"*{256 ** k}") for k in range(n)) + ")"


def obdb_formula(fmt: Dict[str, Any]) -> Optional[str]:
    """OBDb `fmt` (Motorola bit numbering, after SID + echo) as an OBDKit formula."""
    bix = int(fmt.get("bix", 0))
    length = int(fmt["len"])
    if length < 1 or length > 32:
        return None
    start, end = bix // 8, (bix + length - 1) // 8
    n = end - start + 1
    if n > 4:
        return None
    little = bool(fmt.get("blsb"))
    sign = bool(fmt.get("sign"))
    aligned = bix % 8 == 0 and length == 8 * n
    if aligned and sign and not little and n in (1, 2, 4):
        raw = {1: f"s8({byte_ref(start)})", 2: f"s16({start})", 4: f"s32({start})"}[n]
    elif aligned and sign and little and n == 2:
        raw = f"s16le({start})"
    else:
        raw = chunk_expr(start, n, little)
        shift = 8 * n - (bix % 8) - length
        if shift or length < 8 * n:
            raw = f"bits({raw},{shift},{length})"
        if sign:
            half = 2 ** (length - 1)
            raw = f"(({raw}+{half})%{2 * half}-{half})"
    expr = raw
    mul, div, add = fmt.get("mul", 1), fmt.get("div", 1), fmt.get("add", 0)
    if div == 0:
        return None
    if mul != 1:
        expr = f"{expr}*{num(mul)}"
    if div != 1:
        expr = f"{expr}/{num(div)}"
    if add:
        expr = f"{expr}+{num(add)}" if add > 0 else f"{expr}-{num(-add)}"
    return expr


def letters_to_index(tok: str) -> int:
    """Torque/ABRP byte letters: A..Z = 0..25, AA.. = 26.. (case ignored)."""
    tok = tok.upper()
    v = 0
    for ch in tok:
        v = v * 26 + (ord(ch) - ord("A") + 1)
    return v - 1


_UNSUPPORTED = re.compile(r"(&&|\|\||==|!=|<=|>=|(?<![<])<(?![<])|(?<![>])>(?!>)|\?|:)")


def torque_formula(eq: str) -> Optional[str]:
    """ABRP / Torque Pro equation as an OBDKit formula, or None when it cannot be expressed."""
    s = eq.strip()
    # {A:n} = bit n of byte A
    s = re.sub(r"\{\s*([A-Za-z]{1,3})\s*:\s*(\d+)\s*\}", lambda m: f"bit({m.group(1)},{m.group(2)})", s)
    # INT16(A:B) / Int16(A,B) / Int24(A,B,C)
    def ints(m: re.Match) -> str:
        parts = [p.strip() for p in re.split(r"[:,]", m.group(2))]
        width = int(m.group(1)) // 8
        if len(parts) != width:
            raise ValueError("arity")
        return "(" + "+".join(f"{p}*{256 ** (width - 1 - k)}" if k < width - 1 else p
                              for k, p in enumerate(parts)) + ")"
    try:
        s = re.sub(r"(?i)\bint(16|24)\s*\(([^()]*)\)", ints, s)
    except ValueError:
        return None
    s = re.sub(r"(?i)\bsigned\s*\(", "s8(", s)
    if _UNSUPPORTED.search(s):
        return None
    funcs = {"s8", "bit", "bits", "u16", "u24", "u32", "min", "max", "abs", "round", "floor", "ceil", "sqrt"}

    def repl(m: re.Match) -> str:
        tok = m.group(0)
        if tok.lower() in funcs:
            return tok.lower()
        if len(tok) > 3 or not tok.isalpha():
            raise ValueError(tok)
        return byte_ref(letters_to_index(tok))
    try:
        s = re.sub(r"[A-Za-z][A-Za-z0-9]*", repl, s)
    except ValueError:
        return None
    s = s.replace(" ", "")
    try:
        Formula(s)
    except FormulaError:
        return None
    return s


# ---------------------------------------------------------------- vehicles

def split_repo(name: str) -> Tuple[str, str]:
    for mk in MULTI_WORD_MAKES:
        if name == mk or name.startswith(mk + "-"):
            return MAKE_NAMES.get(mk, mk), name[len(mk) + 1:].replace("-", " ") or "All models"
    make, _, model = name.partition("-")
    return MAKE_NAMES.get(make, make), model.replace("-", " ") or "All models"


def years_text(f: Optional[Dict[str, Any]]) -> Optional[str]:
    if not f:
        return None
    parts = []
    if "from" in f and "to" in f:
        parts.append(f"{f['from']}–{f['to']}")
    elif "from" in f:
        parts.append(f"{f['from']} on")
    elif "to" in f:
        parts.append(f"up to {f['to']}")
    if f.get("years"):
        parts.append(", ".join(str(y) for y in f["years"]))
    return "; ".join(parts) or None


def obdb_headers(c: Dict[str, Any]) -> Optional[Tuple[str, Optional[str]]]:
    hdr, rax = c["hdr"].upper(), (c.get("rax") or "").upper() or None
    if len(hdr) == 3:
        return hdr, rax
    if len(hdr) == 4:  # 29-bit: priority + hdr + tester
        pri, tst = c.get("pri", "18").upper(), c.get("tst", "F1").upper()
        full = pri + hdr + tst
        if rax is None:
            rx = None
        elif len(rax) == 2:
            rx = pri + hdr[:2] + tst + rax
        elif len(rax) == 6:
            rx = pri + rax
        elif len(rax) == 8:
            rx = rax
        else:
            return None
        return full, rx
    return None


def command_text(cmd: Dict[str, str]) -> Optional[str]:
    if len(cmd) != 1:
        return None
    sid, rest = next(iter(cmd.items()))
    if sid not in ("01", "21", "22"):
        return None
    rest = rest.upper()
    return " ".join([sid] + [rest[i:i + 2] for i in range(0, len(rest), 2)])


def convert_obdb(path: str, stats: Dict[str, int]) -> Optional[Dict[str, Any]]:
    repo = os.path.splitext(os.path.basename(path))[0]
    if repo in ("SAEJ1979", ".schemas"):
        return None
    with open(path) as fh:
        data = json.load(fh)
    requests = []
    seen = set()
    for c in data.get("commands", []):
        if c.get("dbg"):
            continue
        if c.get("din") or c.get("dout") or c.get("eax") or c.get("init"):
            stats["skipped_session_or_eax"] += 1
            continue
        if c.get("proto") and "15765" not in str(c["proto"]):
            stats["skipped_proto"] += 1
            continue
        hdrs = obdb_headers(c)
        cmd = command_text(c["cmd"])
        if not hdrs or not cmd:
            stats["skipped_cmd"] += 1
            continue
        if cmd.startswith("01 "):
            continue  # generic Mode 01: the app's generic profile already covers it
        signals = []
        for s in c["signals"]:
            fmt = s.get("fmt", {})
            if "map" in fmt:
                stats["skipped_map"] += 1
                continue
            f = obdb_formula(fmt)
            if f is None:
                stats["skipped_width"] += 1
                continue
            Formula(f)  # must parse
            unit = fmt.get("unit")
            sig = {"i": s["id"], "n": s.get("name") or s["id"], "f": f}
            u = UNITS.get(unit, unit)
            if u:
                sig["u"] = u
            if unit in BOOLEAN_UNITS:
                sig["lo"], sig["hi"] = 0, 1
            else:
                sig["lo"] = fmt.get("min", 0)  # OBDb's default minimum is 0
                if "max" in fmt:
                    sig["hi"] = fmt["max"]
            if s.get("path"):
                sig["p"] = s["path"]
            signals.append(sig)
            stats["signals"] += 1
        if not signals:
            continue
        key = (hdrs[0], cmd, years_text(c.get("filter")))
        if key in seen:
            continue
        seen.add(key)
        req = {"h": hdrs[0], "c": cmd, "s": signals}
        if hdrs[1]:
            req["r"] = hdrs[1]
        if c.get("fcm1"):
            req["fc"] = True
        y = years_text(c.get("filter"))
        if y:
            req["y"] = y
        requests.append(req)
        stats["requests"] += 1
    if not requests:
        return None
    make, model = split_repo(repo)
    return {"id": "obdb-" + repo.lower(), "make": make, "model": model, "source": OBDB_SOURCE,
            "url": f"https://github.com/OBDb/{repo}", "requests": requests}


def abrp_vehicle(path: str, root: str, stats: Dict[str, int]) -> Optional[Dict[str, Any]]:
    try:
        with open(path) as fh:
            data = json.load(fh)
    except (json.JSONDecodeError, UnicodeDecodeError):
        return None
    if not isinstance(data, dict):
        return None
    by_req: Dict[Tuple[str, str], List[Dict[str, Any]]] = {}
    receive: Dict[Tuple[str, str], str] = {}
    for key, v in data.items():
        if not isinstance(v, dict) or "command" not in v:
            continue
        eq = v.get("formula") or v.get("equation")
        hdr = (v.get("header") or v.get("ecu") or "").upper()
        cmd = re.sub(r"\s+", "", str(v["command"])).upper()
        # Raw CAN frame (PCI length byte + request + padding), e.g. "03221E3D55555555".
        m = re.fullmatch(r"0([1-7])((?:[0-9A-F]{2})+)", cmd)
        if m and len(m.group(2)) >= 2 * int(m.group(1)) and len(cmd) == 16:
            cmd = m.group(2)[:2 * int(m.group(1))]
        rx = None
        if re.fullmatch(r"DA[0-9A-F]{2}F1", hdr):  # 29-bit physical address without priority
            hdr, rx = "18" + hdr, "18DAF1" + hdr[2:4]
        if not eq or not re.fullmatch(r"[0-9A-F]{3}|[0-9A-F]{8}", hdr) or not re.fullmatch(r"(21|22)[0-9A-F]{2,4}", cmd):
            stats["abrp_skipped"] += 1
            continue
        f = torque_formula(str(eq))
        if f is None:
            stats["abrp_skipped"] += 1
            continue
        name = v.get("label") or key.strip("_").replace("_", " ")
        sig = {"i": "abrp_" + re.sub(r"[^a-z0-9]+", "_", key.lower()).strip("_"), "n": name[:1].upper() + name[1:], "f": f}
        if v.get("unit"):
            sig["u"] = v["unit"]
        for src, dst in (("minValue", "lo"), ("maxValue", "hi"), ("min", "lo"), ("max", "hi")):
            try:
                if src in v and v[src] not in ("", None):
                    sig[dst] = float(v[src])
            except (TypeError, ValueError):
                pass
        cmd_text = " ".join(cmd[i:i + 2] for i in range(0, len(cmd), 2))
        by_req.setdefault((hdr, cmd_text), []).append(sig)
        if rx:
            receive[(hdr, cmd_text)] = rx
        stats["abrp_signals"] += 1
    if not by_req:
        return None
    rel = os.path.relpath(path, root)
    folder = rel.split(os.sep)[0]
    stem = os.path.splitext(os.path.basename(path))[0]
    title = ABRP_MODEL_NAMES.get(stem) or data.get("name") or stem
    make = {"hkmc": "Hyundai/Kia", "gmc": "Chevrolet/GMC", "mg": "MG", "Mini": "MINI"}.get(folder, folder.title())
    requests = []
    for (h, c), sigs in by_req.items():
        req = {"h": h, "c": c, "s": sigs, "fc": True}
        if (h, c) in receive:
            req["r"] = receive[(h, c)]
        requests.append(req)
    vid = "abrp-" + re.sub(r"[^a-z0-9]+", "-", rel.lower().rsplit(".", 1)[0]).strip("-")
    return {"id": vid, "make": make, "model": str(title), "source": ABRP_SOURCE,
            "url": "https://github.com/iternio/ev-obd-pids/blob/main/" + rel.replace(os.sep, "/"),
            "requests": requests}


def torque_csv_vehicle(path: str, root: str, stats: Dict[str, int]) -> Optional[Dict[str, Any]]:
    by_req: Dict[Tuple[str, str], List[Dict[str, Any]]] = {}
    with open(path, newline="", encoding="utf-8-sig") as fh:
        for row in csv.DictReader(fh, skipinitialspace=True):
            row = {k.strip(): (v or "").strip() for k, v in row.items() if k}
            pid = row.get("ModeAndPID", "").lower().removeprefix("0x").upper()
            hdr = row.get("Header", "").upper()
            if not re.fullmatch(r"(21|22)[0-9A-F]{2,4}", pid) or not re.fullmatch(r"[0-9A-F]{3}", hdr):
                stats["torque_skipped"] += 1
                continue
            f = torque_formula(row.get("Equation", ""))
            if f is None:
                stats["torque_skipped"] += 1
                continue
            sig = {"i": "mg_" + re.sub(r"[^a-z0-9]+", "_", row["Name"].lower()).strip("_"), "n": row["Name"], "f": f}
            if row.get("Units"):
                sig["u"] = row["Units"]
            for src, dst in (("Min Value", "lo"), ("Max Value", "hi")):
                try:
                    sig[dst] = float(row[src])
                except (KeyError, ValueError):
                    pass
            cmd_text = " ".join(pid[i:i + 2] for i in range(0, len(pid), 2))
            by_req.setdefault((hdr, cmd_text), []).append(sig)
            stats["torque_signals"] += 1
    if not by_req:
        return None
    title = os.path.splitext(os.path.basename(path))[0]
    rel = os.path.relpath(path, root)
    title = {"ZS_EV 104PIDS_Fixed": "ZS EV (104 PIDs)", "MG ZS EV (Imperial)": "ZS EV (imperial units)"}.get(
        title, title.removeprefix("MG ").strip())
    return {"id": "mgev-" + re.sub(r"[^a-z0-9]+", "-", title.lower()).strip("-"), "make": "MG", "model": title,
            "source": TORQUE_SOURCE,
            "url": "https://github.com/peternixon/MG-EV-OBD-PID/blob/main/" + rel.replace(os.sep, "/"),
            "requests": [{"h": h, "c": c, "s": s, "fc": True} for (h, c), s in by_req.items()]}


# ---------------------------------------------------------------- WiCAN (GPL-3.0, personal builds)

WICAN_SOURCE = "meatpiHQ/wican-fw vehicle profiles, GPL-3.0"


def wican_payload_index(raw: int, multi: bool) -> Optional[int]:
    """WiCAN counts raw CAN frame bytes, PCI bytes included: B0 is the first frame's PCI byte.
    Returns the index in the reassembled message (SID first), or None for a PCI byte."""
    if not multi:
        return raw - 1 if raw >= 1 else None
    if raw < 2:
        return None
    if raw < 8:
        return raw - 2
    frame, offset = divmod(raw - 8, 8)
    return None if offset == 0 else 6 + frame * 7 + offset - 1


def wican_formula(expr: str, echo: int) -> Optional[str]:
    refs = [int(n) for n in re.findall(r"[BS](\d+)", expr)]
    if not refs:
        return None
    multi = max(refs) >= 8  # a single frame holds raw bytes 0..7

    def idx(raw: int) -> int:
        p = wican_payload_index(raw, multi)
        if p is None or p < echo:
            raise ValueError(raw)
        return p - echo

    def span(m: re.Match) -> str:
        kind, a, b = m.group(1), int(m.group(2)), int(m.group(4))
        if b < a or b - a > 3:
            raise ValueError("span")
        ids = [idx(r) for r in range(a, b + 1) if wican_payload_index(r, multi) is not None]
        n = len(ids)
        raw = "+".join(byte_ref(i) + (f"*{256 ** (n - 1 - k)}" if k < n - 1 else "") for k, i in enumerate(ids))
        raw = f"({raw})" if n > 1 else raw
        if kind == "S":
            half = 2 ** (8 * n - 1)
            return f"(({raw}+{half})%{2 * half}-{half})"
        return raw

    try:
        e = re.sub(r"\[([BS])(\d+):([BS])(\d+)\]", lambda m: span(m), expr.replace(" ", ""))
        e = re.sub(r"([BS])(\d+):(\d+)", lambda m: f"bit({byte_ref(idx(int(m.group(2))))},{m.group(3)})", e)
        e = re.sub(r"([BS])(\d+)", lambda m: (f"s8({byte_ref(idx(int(m.group(2))))})" if m.group(1) == "S"
                                              else byte_ref(idx(int(m.group(2))))), e)
        Formula(e)
    except (ValueError, FormulaError):
        return None
    return e


def wican_vehicles(path: str, stats: Dict[str, int]) -> List[Dict[str, Any]]:
    with open(path) as fh:
        cars = json.load(fh)["cars"]
    out = []
    for car in cars:
        title = car["car_model"]
        if title.startswith("AAA"):
            continue
        state = {"proto": "6", "sh": None, "cra": None, "fc": None, "cp": "18"}

        def apply(cmds: str) -> None:
            for c in (x.strip().upper().replace(" ", "") for x in cmds.split(";")):
                if c.startswith("ATSP"):
                    state["proto"] = c[4:] or state["proto"]
                elif c.startswith("ATSH"):
                    state["sh"] = c[4:]
                elif c.startswith("ATCRA"):
                    state["cra"] = c[5:] or None
                elif c == "ATAR":
                    state["cra"] = None
                elif c.startswith("ATFCSH"):
                    state["fc"] = c[6:]
                elif c.startswith("ATCP"):
                    state["cp"] = c[4:]
                elif c.startswith("STCAFCP") and "," in c:
                    a, b = c[7:].split(",", 1)
                    state["fc"], state["cra"] = a, b

        apply(car.get("init", ""))
        by_req: Dict[Tuple[str, str], Dict[str, Any]] = {}
        for pid in car["pids"]:
            apply(pid.get("pid_init", ""))
            cmd = pid["pid"].upper()
            if len(cmd) % 2 == 1:
                cmd = cmd[:-1]  # trailing ELM "expected frames" digit
            if not re.fullmatch(r"(21[0-9A-F]{2}|22[0-9A-F]{4})", cmd):
                stats["wican_skipped"] += len(pid["parameters"])
                continue
            sh = state["sh"] or ""
            can29 = state["proto"] in ("7", "9", "B") or len(sh) == 8 or (len(sh) == 6 and sh[:3] != "000")
            if len(sh) == 3:
                hdr = sh
            elif len(sh) == 6 and not can29:
                hdr = sh[3:]
            elif len(sh) == 6:
                hdr = state["cp"] + sh
            elif len(sh) == 8:
                hdr = sh
            else:
                stats["wican_skipped"] += len(pid["parameters"])
                continue
            echo = len(cmd) // 2
            text = " ".join(cmd[i:i + 2] for i in range(0, len(cmd), 2))
            req = by_req.setdefault((hdr, text), {"h": hdr, "c": text, "s": [], "fc": True})
            if state["cra"] and len(state["cra"]) in (3, 8):
                req["r"] = state["cra"]
            for q in pid["parameters"]:
                f = wican_formula(q["expression"], echo)
                if f is None:
                    stats["wican_skipped"] += 1
                    continue
                sig = {"i": "wican_" + re.sub(r"[^a-z0-9]+", "_", q["name"].lower()).strip("_"),
                       "n": q["name"].replace("_", " ").title(), "f": f}
                if q.get("unit") and q["unit"] not in ("none", "-"):
                    sig["u"] = q["unit"]
                for src, dst in (("min", "lo"), ("max", "hi")):
                    try:
                        if q.get(src) not in (None, ""):
                            sig[dst] = float(q[src])
                    except (TypeError, ValueError):
                        pass
                req["s"].append(sig)
                stats["wican_signals"] += 1
        requests = [r for r in by_req.values() if r["s"]]
        if not requests:
            continue
        make, _, model = title.partition(":")
        if not model:
            make, _, model = title.partition(" ")
        out.append({"id": "wican-" + re.sub(r"[^a-z0-9]+", "-", title.lower()).strip("-")[:60],
                    "make": make.strip(), "model": model.strip(), "source": WICAN_SOURCE,
                    "url": "https://github.com/meatpiHQ/wican-fw", "requests": requests})
    return out


# ---------------------------------------------------------------- OBDb test cases

def payload_from_response(text: str, command: str, reply_header: Optional[str] = None) -> Optional[List[int]]:
    """ISO-TP frames as captured by OBDb (header + PCI + data) → bytes after SID + echo."""
    lines = [ln.strip().replace(" ", "") for ln in text.strip().splitlines() if ln.strip()]
    want = [int(b, 16) for b in command.split()]
    want[0] += 0x40
    complete: List[List[int]] = []
    partial: Dict[str, List[int]] = {}
    length: Dict[str, int] = {}
    for ln in lines:
        hlen = 3 if len(ln) % 2 == 1 else 8
        try:
            hdr, data = ln[:hlen], bytes.fromhex(ln[hlen:])
        except ValueError:
            continue  # e.g. the echoed request line
        if not data or (reply_header and hdr.upper() != reply_header.upper()):
            continue
        pci = data[0] >> 4
        if pci == 0:
            complete.append(list(data[1:1 + (data[0] & 0x0F)]))
        elif pci == 1 and len(data) >= 2:
            length[hdr] = ((data[0] & 0x0F) << 8) | data[1]
            partial[hdr] = list(data[2:])
        elif pci == 2 and hdr in partial:
            partial[hdr].extend(data[1:])
            if len(partial[hdr]) >= length[hdr]:
                complete.append(partial.pop(hdr)[:length[hdr]])
    # Like the app's ResponseMatcher: the message that answers *this* request.
    # When the ECU answered more than once, the newest answer counts (as in OBDb's own tests).
    for msg in reversed(complete):
        if msg[:len(want)] == want:
            return msg[len(want):]
    return None


def check_against_tests(test_roots: List[str], vehicles: Dict[str, Dict[str, Any]], fixtures_out: Optional[str]) -> Tuple[int, int, List[str]]:
    import yaml  # only needed for the self-check

    by_signal: Dict[str, Tuple[str, Dict[str, Any]]] = {}
    for v in vehicles.values():
        for r in v["requests"]:
            for s in r["s"]:
                by_signal.setdefault(v["id"] + "/" + s["i"], (r, s))
    passed = failed = 0
    failures: List[str] = []
    fixtures: List[Dict[str, Any]] = []
    per_vehicle: Dict[str, int] = {}
    for root in test_roots:
        repo = os.path.basename(root.rstrip("/"))
        vid = "obdb-" + repo.lower()
        for path in glob.glob(os.path.join(root, "tests", "test_cases", "*", "commands", "*.yaml")):
            with open(path) as fh:
                doc = yaml.safe_load(fh)
            for case in doc.get("test_cases", []):
                for sig_id, want in (case.get("expected_values") or {}).items():
                    hit = by_signal.get(vid + "/" + sig_id)
                    if not hit or not isinstance(want, (int, float)) or isinstance(want, bool):
                        continue
                    req, sig = hit
                    cmd = req["c"]
                    rx = req.get("r") or (format(int(req["h"], 16) + 8, "X") if len(req["h"]) == 3 else None)
                    payload = payload_from_response(str(case["response"]), cmd, rx)
                    if payload is None:
                        continue
                    try:
                        got = Formula(sig["f"]).evaluate(payload)
                    except FormulaError:
                        continue  # reply shorter than the field: the app reports this too
                    lo, hi = sig.get("lo"), sig.get("hi")
                    if lo is not None and got < lo:
                        got = lo
                    if hi is not None and got > hi:
                        got = hi
                    if abs(got - want) <= max(1e-3, abs(want) * 1e-4):
                        passed += 1
                        per_vehicle[vid] = per_vehicle.get(vid, 0) + 1
                        if fixtures_out is not None and per_vehicle[vid] <= 3000 and per_vehicle[vid] % 30 == 0:
                            fixtures.append({"vehicle": vid, "signal": sig_id, "formula": sig["f"],
                                             "bytes": "".join(f"{b:02X}" for b in payload), "expected": want,
                                             "lo": lo, "hi": hi})
                    else:
                        failed += 1
                        if len(failures) < 20:
                            failures.append(f"{repo} {sig_id}: {sig['f']} -> {got} want {want}")
    if fixtures_out:
        with open(fixtures_out, "w") as fh:
            json.dump(fixtures, fh, indent=0)
    return passed, failed, failures


# ---------------------------------------------------------------- main

def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--obdb")
    ap.add_argument("--obdb-tests", nargs="*", default=[])
    ap.add_argument("--abrp")
    ap.add_argument("--torque-csv")
    ap.add_argument("--fixtures-out")
    ap.add_argument("--wican", help="wican-fw vehicle_profiles.json (GPL-3.0: personal builds only)")
    ap.add_argument("--out", required=True)
    a = ap.parse_args()

    stats: Dict[str, int] = {k: 0 for k in ("requests", "signals", "skipped_session_or_eax", "skipped_proto",
                                            "skipped_cmd", "skipped_map", "skipped_width", "abrp_signals",
                                            "abrp_skipped", "torque_signals", "torque_skipped",
                                            "wican_signals", "wican_skipped")}
    vehicles: Dict[str, Dict[str, Any]] = {}
    if a.obdb:
        for p in sorted(glob.glob(os.path.join(a.obdb, "*.json"))):
            v = convert_obdb(p, stats)
            if v:
                vehicles[v["id"]] = v
    if a.abrp:
        for p in sorted(glob.glob(os.path.join(a.abrp, "**", "*.json"), recursive=True)):
            if os.path.basename(p) == "obdble_cars.json":
                continue
            v = abrp_vehicle(p, a.abrp, stats)
            if v:
                vehicles[v["id"]] = v
    if a.torque_csv:
        for p in sorted(glob.glob(os.path.join(a.torque_csv, "**", "*.csv"), recursive=True)):
            v = torque_csv_vehicle(p, a.torque_csv, stats)
            if v:
                vehicles[v["id"]] = v

    if a.wican:
        for v in wican_vehicles(a.wican, stats):
            vehicles[v["id"]] = v

    vdir = os.path.join(a.out, "vehicles")
    os.makedirs(vdir, exist_ok=True)
    for old in glob.glob(os.path.join(vdir, "*.json")):
        os.remove(old)
    index = []
    for vid in sorted(vehicles, key=lambda k: (vehicles[k]["make"].lower(), vehicles[k]["model"].lower())):
        v = vehicles[vid]
        with open(os.path.join(vdir, vid + ".json"), "w") as fh:
            json.dump(v, fh, ensure_ascii=False, separators=(",", ":"))
        index.append({"id": vid, "make": v["make"], "model": v["model"], "source": v["source"],
                      "requests": len(v["requests"]), "signals": sum(len(r["s"]) for r in v["requests"])})
    with open(os.path.join(a.out, "index.json"), "w") as fh:
        json.dump({"generated_by": "tools/import_community.py", "vehicles": index}, fh, ensure_ascii=False, indent=0)

    print(json.dumps(stats, indent=1))
    print(f"{len(index)} vehicles written to {a.out}")
    if a.obdb_tests:
        ok, bad, fails = check_against_tests(a.obdb_tests, vehicles, a.fixtures_out)
        print(f"OBDb test cases: {ok} passed, {bad} failed")
        for f in fails:
            print("  FAIL", f)
        if bad:
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
