#!/usr/bin/env python3
"""OBDKit protocol log analyzer (companion to the iOS Raw Terminal / sniffer).

Subcommands
  analyze  LOG            per request: byte-offset statistics, constant/counter/flag/analog
                          classification, bit toggles, 16-bit endianness and signedness hints,
                          and scale/offset fits against REF ground-truth lines.
  decode   LOG -p PROFILE decode a log with a vehicle profile's formulas (checks a profile
                          against a capture before it goes into the app).
  synth    OUT            write a synthetic Toyota Mode 21 + EV UDS log with known formulas
                          (demo / self-test of the analyzer).

Accepted input
  * OBDKit TrafficLog exports:  2026-12-07T10:15:02.123Z TX 21 01
                                2026-12-07T10:15:02.301Z RX 83 F1 13 61 01 ...
                                2026-12-07T10:15:03.000Z REF engine_rpm=850
  * Plain terminal transcripts: ">21 01" (or "> 21 01") marks a command, hex lines that follow
    are its reply, "# REF name=value" lines give ground truth. Lines are ~100 ms apart unless
    timestamped.

Only the standard library is used, so it runs on any Mac/Linux Python 3.8+.
"""
from __future__ import annotations

import argparse
import json
import math
import os
import random
import re
import sys
from collections import defaultdict
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from typing import Dict, List, Optional, Sequence, Tuple

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from obdformula import Formula, FormulaError  # noqa: E402

# --------------------------------------------------------------------------------------
# Log parsing
# --------------------------------------------------------------------------------------

_TS_LINE = re.compile(r"^(\d{4}-\d{2}-\d{2}T[\d:.]+Z?)\s+(TX|RX|EV|NOTE|REF)\s?(.*)$")
_HEX_LINE = re.compile(r"^[0-9A-Fa-f ]+$")
_ELM_STATUS = ("NO DATA", "?", "STOPPED", "SEARCHING", "BUS INIT", "UNABLE", "CAN ERROR",
               "BUFFER FULL", "BUS BUSY", "BUS ERROR", "DATA ERROR", "OK", "ELM")


@dataclass
class Exchange:
    t: float                    # seconds since log start (TX time)
    command: str                # normalised, e.g. "21 01"
    rx_lines: List[str] = field(default_factory=list)
    t_rx: Optional[float] = None  # time of the first reply line (used to align REF values)


@dataclass
class Log:
    exchanges: List[Exchange]
    refs: Dict[str, List[Tuple[float, float]]]


def _parse_ts(s: str) -> float:
    s = s.rstrip("Z")
    dt = datetime.fromisoformat(s).replace(tzinfo=timezone.utc)
    return dt.timestamp()


def norm_hex(s: str) -> str:
    compact = re.sub(r"[\s]", "", s).upper()
    return " ".join(compact[i:i + 2] for i in range(0, len(compact), 2))


def parse_log(text: str) -> Log:
    exchanges: List[Exchange] = []
    refs: Dict[str, List[Tuple[float, float]]] = defaultdict(list)
    t0: Optional[float] = None
    synthetic_t = 0.0

    for raw in text.splitlines():
        line = raw.strip()
        if not line:
            continue
        m = _TS_LINE.match(line)
        if m:
            ts = _parse_ts(m.group(1))
            if t0 is None:
                t0 = ts
            t, kind, body = ts - t0, m.group(2), m.group(3).strip()
        else:
            synthetic_t += 0.1
            t = synthetic_t
            if line.startswith("#"):
                body = line.lstrip("#").strip()
                if body.upper().startswith("REF "):
                    kind, body = "REF", body[4:].strip()
                else:
                    kind = "NOTE"
            elif line.startswith(">"):
                kind, body = "TX", line.lstrip(">").strip()
            else:
                kind, body = "RX", line
            if not body:
                continue

        if kind == "TX":
            cmd = body.strip()
            if not cmd.upper().startswith(("AT", "ST")) and _HEX_LINE.match(cmd):
                cmd = norm_hex(cmd)
            exchanges.append(Exchange(t=t, command=cmd.upper()))
        elif kind == "RX" and exchanges:
            if exchanges[-1].t_rx is None:
                exchanges[-1].t_rx = t
            exchanges[-1].rx_lines.append(body.upper())
        elif kind == "REF":
            for part in re.split(r"[,\s]+", body):
                if "=" in part:
                    k, v = part.split("=", 1)
                    try:
                        refs[k.strip()].append((t, float(v)))
                    except ValueError:
                        pass
    return Log(exchanges, dict(refs))


# --------------------------------------------------------------------------------------
# Frame parsing (mirrors Sources/OBDKit/Protocol/ELMReply.swift)
# --------------------------------------------------------------------------------------

def is_data_line(u: str) -> bool:
    if any(u.startswith(s) for s in _ELM_STATUS) or u.endswith("ERROR"):
        return False
    body = u.split(":", 1)[1] if re.match(r"^[0-9A-F]:", u) else u
    compact = body.replace(" ", "")
    return bool(compact) and all(c in "0123456789ABCDEF" for c in compact)


def detect_bus(lines: Sequence[str]) -> str:
    for l in lines:
        parts = l.split()
        if parts and len(parts[0]) == 3:
            return "can11"
        if parts and len(parts[0]) == 8:
            return "can29"
        if parts and len(parts[0]) == 2:
            return "kline"
    return "kline"


def kline_message(b: List[int]) -> Optional[Tuple[str, List[int], bool]]:
    if len(b) < 4:
        return None
    fmt = b[0]
    start, end = 3, len(b) - 1
    if fmt & 0x80:
        ln = fmt & 0x3F
        if ln == 0:
            if len(b) < 5:
                return None
            start, end = 4, min(len(b) - 1, 4 + b[3])
        else:
            end = min(len(b) - 1, 3 + ln)
    if start >= end:
        return None
    valid = (sum(b[:-1]) & 0xFF) == b[-1]
    return "%02X" % b[2], b[start:end], valid


class ISOTP:
    def __init__(self):
        self.partials: Dict[str, dict] = {}
        self.completed: List[Tuple[str, List[int]]] = []
        self.errors: List[str] = []

    def push(self, cid: str, f: List[int]):
        if not f:
            return
        pci = f[0] >> 4
        if pci == 0:
            ln, st = f[0] & 0x0F, 1
            if ln == 0 and len(f) > 1:
                ln, st = f[1], 2
            if ln and len(f) >= st + ln:
                self.completed.append((cid, f[st:st + ln]))
            else:
                self.errors.append(f"{cid}: bad single frame")
        elif pci == 1:
            ln = ((f[0] & 0x0F) << 8) | f[1]
            self.partials[cid] = {"len": ln, "data": f[2:], "seq": 1}
            self._finish(cid)
        elif pci == 2:
            p = self.partials.get(cid)
            if not p:
                self.errors.append(f"{cid}: CF without FF")
                return
            if (f[0] & 0x0F) != p["seq"]:
                self.errors.append(f"{cid}: sequence error")
                del self.partials[cid]
                return
            p["data"] += f[1:]
            p["seq"] = (p["seq"] + 1) & 0x0F
            self._finish(cid)

    def _finish(self, cid):
        p = self.partials[cid]
        if len(p["data"]) >= p["len"]:
            self.completed.append((cid, p["data"][:p["len"]]))
            del self.partials[cid]


def messages(lines: Sequence[str], bus: str = "auto", headers: bool = True) -> List[Tuple[str, List[int]]]:
    data = [l for l in lines if is_data_line(l)]
    if not data:
        return []
    if not headers:
        return [("?", [int(x, 16) for x in l.split()]) for l in data if ":" not in l]
    if bus == "auto":
        bus = detect_bus(data)
    if bus in ("can11", "can29"):
        idlen = 3 if bus == "can11" else 8
        tp = ISOTP()
        for l in data:
            c = l.replace(" ", "")
            if len(c) > idlen and (len(c) - idlen) % 2 == 0:
                tp.push(c[:idlen], [int(c[i:i + 2], 16) for i in range(idlen, len(c), 2)])
        return tp.completed
    out = []
    for l in data:
        c = l.replace(" ", "")
        if len(c) % 2:
            continue
        m = kline_message([int(c[i:i + 2], 16) for i in range(0, len(c), 2)])
        if m:
            out.append((m[0], m[1]))
    return out


def positive_data(command: str, msgs, echo: Optional[int] = None) -> Optional[Tuple[str, List[int]]]:
    req = [int(x, 16) for x in command.split()]
    if not req:
        return None
    sid = req[0]
    e = len(req) - 1 if echo is None else echo
    for src, p in msgs:
        if p and p[0] == (sid + 0x40) & 0xFF and p[1:1 + e] == req[1:1 + e]:
            return src, p[1 + e:]
    return None


# --------------------------------------------------------------------------------------
# Analysis
# --------------------------------------------------------------------------------------

@dataclass
class Series:
    command: str
    source: str
    t: List[float]
    data: List[List[int]]


def collect_series(log: Log, bus: str, headers: bool) -> List[Series]:
    groups: Dict[Tuple[str, str], Series] = {}
    for ex in log.exchanges:
        if ex.command.startswith(("AT", "ST")):
            continue
        pd = positive_data(ex.command, messages(ex.rx_lines, bus, headers))
        if not pd:
            continue
        src, d = pd
        key = (ex.command, src)
        s = groups.setdefault(key, Series(ex.command, src, [], []))
        s.t.append(ex.t_rx if ex.t_rx is not None else ex.t)
        s.data.append(d)
    return list(groups.values())


def classify_byte(vals: List[int]) -> str:
    distinct = sorted(set(vals))
    if len(distinct) == 1:
        return "const"
    diffs = [(b - a) & 0xFF for a, b in zip(vals, vals[1:])]
    if len(vals) > 4 and all(d in (0, 1) for d in diffs) and sum(diffs) > len(diffs) // 2:
        return "counter"
    ored = 0
    for v in distinct:
        ored |= v ^ distinct[0]
    if len(distinct) <= 4 and bin(ored).count("1") <= 2:
        return "flags"
    return "analog"


def bit_toggles(vals: List[int]) -> List[int]:
    t = [0] * 8
    for a, b in zip(vals, vals[1:]):
        x = a ^ b
        for bit in range(8):
            if x >> bit & 1:
                t[bit] += 1
    return t


def endian_score(hi: List[int], lo: List[int]) -> float:
    """Fraction of large low-byte jumps (wraps) that coincide with a +-1 step of the high byte.
    ~1.0 => (hi, lo) is a big-endian 16-bit pair. Returns -1 when there were no wraps."""
    wraps = hits = 0
    for i in range(1, len(lo)):
        dl = lo[i] - lo[i - 1]
        if abs(dl) > 128:
            wraps += 1
            dh = hi[i] - hi[i - 1]
            if (dl < 0 and dh == 1) or (dl > 0 and dh == -1):
                hits += 1
    return hits / wraps if wraps else -1.0


def smoothness(vals: List[float]) -> float:
    if len(vals) < 3:
        return 0.0
    rng = (max(vals) - min(vals)) or 1.0
    steps = sorted(abs(b - a) for a, b in zip(vals, vals[1:]))
    return steps[len(steps) // 2] / rng


# Candidate raw extractions: (label, formula-template, function)
def _candidates(width: int):
    c = []
    for i in range(width):
        c.append((f"u8[{i}]", _letter(i), lambda d, i=i: d[i]))
        c.append((f"s8[{i}]", f"s8({_letter(i)})", lambda d, i=i: d[i] - 256 if d[i] > 127 else d[i]))
    for i in range(width - 1):
        c.append((f"u16be[{i}]", f"u16({i})", lambda d, i=i: d[i] * 256 + d[i + 1]))
        c.append((f"s16be[{i}]", f"s16({i})", lambda d, i=i: _s16(d[i] * 256 + d[i + 1])))
        c.append((f"u16le[{i}]", f"u16le({i})", lambda d, i=i: d[i + 1] * 256 + d[i]))
        c.append((f"s16le[{i}]", f"s16le({i})", lambda d, i=i: _s16(d[i + 1] * 256 + d[i])))
    return c


def _letter(i: int) -> str:
    return chr(65 + i) if i < 26 else f"[{i}]"


def _s16(v: int) -> int:
    return v - 65536 if v > 32767 else v


NICE_SCALES = [1, 0.1, 0.01, 0.001, 0.25, 0.5, 0.125, 0.02, 1 / 32, 100 / 255, 100 / 128, 2, 4, 10, 0.05, 0.2,
               1 / 1.28, 0.0625, 1 / 1024, 1 / 2.55]
NICE_OFFSETS = [0, -40, -50, -128, -100, -273.15, -64, -125, -30]


def _fmt_scale(formula: str, scale: float, offset: float) -> str:
    out = formula
    if abs(scale - 1) > 1e-9:
        inv = 1 / scale
        if abs(inv - round(inv)) < 1e-6 and round(inv) != 0:
            out = f"{out}/{int(round(inv))}"
        elif abs(scale - 100 / 255) < 1e-9:
            out = f"{out}*100/255"
        elif abs(scale - 100 / 128) < 1e-9:
            out = f"({out})*100/128"
        else:
            out = f"{out}*{scale:g}"
    if abs(offset) > 1e-9:
        out = f"{out}{offset:+g}"
    return out


def linfit(xs: List[float], ys: List[float]) -> Optional[Tuple[float, float, float]]:
    n = len(xs)
    if n < 3:
        return None
    mx, my = sum(xs) / n, sum(ys) / n
    sxx = sum((x - mx) ** 2 for x in xs)
    syy = sum((y - my) ** 2 for y in ys)
    if sxx == 0 or syy == 0:
        return None
    sxy = sum((x - mx) * (y - my) for x, y in zip(xs, ys))
    a = sxy / sxx
    b = my - a * mx
    r2 = sxy * sxy / (sxx * syy)
    return a, b, r2


def snap(a: float, b: float, xs, ys) -> Tuple[float, float, float, bool]:
    """Prefer a 'nice' scale/offset (1/4, 0.1, -40 ...) when it explains the data as well as
    the raw least-squares fit, within one LSB of the scale (REF values are usually rounded)."""
    raw = _rmse(a, b, xs, ys)
    best = min(((s, o, _rmse(s, o, xs, ys)) for s in NICE_SCALES for o in NICE_OFFSETS), key=lambda x: x[2])
    if best[2] <= max(raw * 1.5, abs(best[0])):
        return best[0], best[1], best[2], True
    return a, b, raw, False


def _rmse(a, b, xs, ys):
    return math.sqrt(sum((a * x + b - y) ** 2 for x, y in zip(xs, ys)) / len(xs))


def nearest(series: Series, t: float, window: float) -> Optional[List[int]]:
    best, bd = None, window
    for ts, d in zip(series.t, series.data):
        dt = abs(ts - t)
        if dt <= bd:
            best, bd = d, dt
    return best


def fit_refs(series: Series, refs: Dict[str, List[Tuple[float, float]]], window: float, top: int = 3):
    width = min(len(d) for d in series.data)
    results = {}
    for name, pts in refs.items():
        pairs = [(nearest(series, t, window), v) for t, v in pts]
        pairs = [(d, v) for d, v in pairs if d is not None]
        if len(pairs) < 3:
            continue
        ranked = []
        for label, ftemplate, fn in _candidates(width):
            xs = [float(fn(d)) for d, _ in pairs]
            ys = [v for _, v in pairs]
            r = linfit(xs, ys)
            if not r or r[2] < 0.9:
                continue
            s, o, e, nice = snap(r[0], r[1], xs, ys)
            ranked.append((r[2], label, _fmt_scale(ftemplate, s, o), e, len(pairs), nice))
        # Equal quality (to 3 decimals of R²): prefer nice scale/offset, then unsigned/8-bit (simpler).
        ranked.sort(key=lambda x: (-round(x[0], 3), not x[5], x[1].startswith("s"), len(x[1]), x[1]))
        if ranked:
            results[name] = ranked[:top]
    return results


def analyze(log: Log, bus: str, headers: bool, window: float, out=sys.stdout):
    series = collect_series(log, bus, headers)
    if not series:
        print("No positive responses found. Check --bus / --no-headers.", file=out)
        return {}
    report = {}
    for s in series:
        lengths = sorted({len(d) for d in s.data})
        width = min(lengths)
        print(f"\n=== {s.command}  from {s.source}  ({len(s.data)} replies, data length {lengths}) ===", file=out)
        print(" off  letter  class    min  max  distinct  bit-toggles(7..0)", file=out)
        classes = []
        for i in range(width):
            col = [d[i] for d in s.data]
            cls = classify_byte(col)
            classes.append(cls)
            tog = bit_toggles(col)
            tog_s = " ".join(f"{x:>2}" for x in reversed(tog)) if cls in ("flags", "analog") else ""
            print(f" {i:>3}  {_letter(i):>6}  {cls:<7} {min(col):>4} {max(col):>4} {len(set(col)):>9}  {tog_s}", file=out)

        hints = []
        for i in range(width - 1):
            if classes[i] in ("const", "analog") and classes[i + 1] == "analog":
                hi = [d[i] for d in s.data]
                lo = [d[i + 1] for d in s.data]
                be, le = endian_score(hi, lo), endian_score(lo, hi)
                if be >= 0.8 and len(set(hi)) > 1:
                    hints.append(f"bytes {i},{i+1}: big-endian 16-bit (wrap score {be:.2f}) -> u16({i})")
                elif le >= 0.8 and len(set(lo)) > 1:
                    hints.append(f"bytes {i},{i+1}: little-endian 16-bit (wrap score {le:.2f}) -> u16le({i})")
        for i in range(width):
            col = [d[i] for d in s.data]
            if classes[i] == "analog" and min(col) < 20 and max(col) > 235 and \
                    not any(40 < v < 215 for v in col):
                hints.append(f"byte {i}: values hug 0 and 255 -> probably signed, try s8({_letter(i)})")
        if hints:
            print(" hints:", file=out)
            for h in hints:
                print("   " + h, file=out)

        fits = fit_refs(s, log.refs, window)
        for name, ranked in fits.items():
            print(f" REF {name}: best candidates", file=out)
            for r2, label, formula, rmse, n, _nice in ranked:
                print(f"   {formula:<22} R²={r2:.4f}  rmse={rmse:.3g}  ({label}, n={n})", file=out)
        report[f"{s.command}@{s.source}"] = {"classes": classes, "hints": hints,
                                              "fits": {k: [r[2] for r in v] for k, v in fits.items()}}
    return report


# --------------------------------------------------------------------------------------
# Decode with a profile
# --------------------------------------------------------------------------------------

def decode(log: Log, profile: dict, bus: str, headers: bool, out=sys.stdout):
    reqs = {norm_hex(r["command"]): r for r in profile.get("requests", [])}
    compiled = {}
    for r in profile.get("requests", []):
        for sig in r.get("signals", []):
            compiled[sig["id"]] = Formula(sig["formula"])
    derived = [(d, Formula(d["formula"])) for d in profile.get("derived", [])]
    latest: Dict[str, float] = {}
    rows = []
    for ex in log.exchanges:
        r = reqs.get(ex.command)
        if not r:
            continue
        pd = positive_data(ex.command, messages(ex.rx_lines, bus, headers), r.get("echoBytes"))
        if not pd:
            print(f"{ex.t:8.3f}  {ex.command}: no positive response {ex.rx_lines}", file=out)
            continue
        vals = {}
        for sig in r.get("signals", []):
            try:
                vals[sig["id"]] = compiled[sig["id"]].evaluate(pd[1])
            except FormulaError as e:
                vals[sig["id"]] = f"ERR {e}"
        latest.update({k: v for k, v in vals.items() if isinstance(v, float)})
        for d, f in derived:
            try:
                vals[d["id"]] = f.evaluate([], latest)
            except FormulaError:
                pass
        rows.append((ex.t, ex.command, vals))
        print(f"{ex.t:8.3f}  {ex.command:<9} " +
              "  ".join(f"{k}={v:.2f}" if isinstance(v, float) else f"{k}={v}" for k, v in vals.items()), file=out)
    return rows


# --------------------------------------------------------------------------------------
# Synthetic log (known ground truth)
# --------------------------------------------------------------------------------------

def _kline_frame(src: int, data: List[int]) -> str:
    b = [0x80 | len(data), 0xF1, src] + data
    b.append(sum(b) & 0xFF)
    return " ".join("%02X" % x for x in b)


def _can_frames(cid: str, payload: List[int]) -> List[str]:
    if len(payload) <= 7:
        f = [len(payload)] + payload
        return [cid + " " + " ".join("%02X" % x for x in f + [0xAA] * (8 - len(f)))]
    frames = [[0x10 | (len(payload) >> 8), len(payload) & 0xFF] + payload[:6]]
    rest, seq = payload[6:], 1
    while rest:
        chunk, rest = rest[:7], rest[7:]
        frames.append([0x20 | seq] + chunk + [0xAA] * (7 - len(chunk)))
        seq = (seq + 1) & 0x0F
    return [cid + " " + " ".join("%02X" % x for x in f) for f in frames]


def synth(n: int = 120, seed: int = 7) -> str:
    """Toyota-style 21 01 block + EV 22 01 01 BMS block, with REF ground truth.

    21 01 data layout (truth):  u16(0)/4 rpm | C-40 coolant | D flags | E counter | F const |
                                s8(G) fuel temp delta | u16le(7)/10 boost kPa
    22 01 01 (truth): E/2 SoC | s16(10)/10 current | u16(12)/10 voltage
    """
    rnd = random.Random(seed)
    t = datetime(2026, 12, 7, 10, 0, 0, tzinfo=timezone.utc)
    lines = []

    def ts():
        return t.strftime("%Y-%m-%dT%H:%M:%S.") + f"{t.microsecond // 1000:03d}Z"

    for k in ["ATZ", "ATE0", "ATH1", "ATSP4", "ATIB96", "ATIIA13", "ATSH 81 13 F1", "ATSW00", "ATSI"]:
        lines.append(f"{ts()} TX {k}")
        lines.append(f"{ts()} RX " + ("BUS INIT: ...OK" if k == "ATSI" else "ELM327 v1.5" if k == "ATZ" else "OK"))
        t += timedelta(milliseconds=20)

    rpm, coolant, counter = 650.0, 30.0, 0
    for i in range(n):
        rpm = max(600, min(3800, rpm + rnd.uniform(-180, 220)))
        coolant = min(92, coolant + rnd.uniform(0, 0.8))
        counter = (counter + 1) & 0xFF
        raw_rpm = int(rpm * 4)
        flags = 0x10 | (0x01 if rpm > 1500 else 0) | (0x04 if i % 20 < 10 else 0)
        fuel_delta = int(rnd.uniform(-12, 12)) & 0xFF
        boost = int((100 + (rpm - 600) / 30) * 10)
        data = [0x61, 0x01, raw_rpm >> 8, raw_rpm & 0xFF, int(coolant + 40), flags, counter, 0x5A,
                fuel_delta, boost & 0xFF, boost >> 8]
        lines.append(f"{ts()} TX 21 01")
        t += timedelta(milliseconds=90)
        lines.append(f"{ts()} RX {_kline_frame(0x13, data)}")
        if i % 4 == 0:
            lines.append(f"{ts()} REF engine_rpm={round(rpm)} coolant={int(coolant)}")
        t += timedelta(milliseconds=70)

    lines.append(f"{ts()} NOTE switching to EV capture")
    soc, volts, amps = 80.0, 360.0, 0.0
    for i in range(60):
        amps = max(-150, min(300, amps + rnd.uniform(-40, 40)))
        volts = 360 - amps * 0.05 + rnd.uniform(-2.0, 2.0)  # sag + independent noise
        soc -= 0.05
        payload = [0x62, 0x01, 0x01] + [0xFF] * 40
        d = payload[3:]
        d[4] = int(soc * 2)
        cur = int(amps * 10) & 0xFFFF
        d[10], d[11] = cur >> 8, cur & 0xFF
        v = int(volts * 10)
        d[12], d[13] = v >> 8, v & 0xFF
        for j in range(14, 20):
            d[j] = 25 + rnd.randint(0, 3)
        d[23], d[25] = int(4.05 * 50), int(4.01 * 50)
        payload = payload[:3] + d
        lines.append(f"{ts()} TX 22 01 01")
        t += timedelta(milliseconds=40)
        for f in _can_frames("7EC", payload):
            lines.append(f"{ts()} RX {f}")
        if i % 3 == 0:
            lines.append(f"{ts()} REF hv_current={amps:.1f} hv_voltage={volts:.1f} soc={soc:.1f}")
        t += timedelta(milliseconds=460)
    return "\n".join(lines) + "\n"


# --------------------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------------------

def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)

    def common(p):
        p.add_argument("log")
        p.add_argument("--bus", choices=["auto", "can11", "can29", "kline"], default="auto")
        p.add_argument("--no-headers", action="store_true", help="log was captured with ATH0")

    a = sub.add_parser("analyze")
    common(a)
    a.add_argument("--window", type=float, default=0.5, help="max seconds between a REF and a reply")
    a.add_argument("--json", help="also write the report as JSON")

    d = sub.add_parser("decode")
    common(d)
    d.add_argument("-p", "--profile", required=True)

    s = sub.add_parser("synth")
    s.add_argument("out")
    s.add_argument("-n", type=int, default=120)

    args = ap.parse_args(argv)
    if args.cmd == "synth":
        with open(args.out, "w") as f:
            f.write(synth(args.n))
        print(f"wrote {args.out}")
        return 0

    with open(args.log) as f:
        log = parse_log(f.read())
    if args.cmd == "analyze":
        rep = analyze(log, args.bus, not args.no_headers, args.window)
        if args.json:
            with open(args.json, "w") as f:
                json.dump(rep, f, indent=2)
    else:
        with open(args.profile) as f:
            decode(log, json.load(f), args.bus, not args.no_headers)
    return 0


if __name__ == "__main__":
    sys.exit(main())
