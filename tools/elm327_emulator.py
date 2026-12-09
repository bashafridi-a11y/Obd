#!/usr/bin/env python3
"""ELM327 / clone / STN adapter emulator with simulated vehicles.

Point the iOS app (Simulator or device on the same Wi-Fi) at <mac-ip>:35000 to test the
transport, adapter profiling, clone fallbacks, the Toyota K-Line auto-probe and keep-alive,
ISO-TP reassembly and the analyzer, without a car.

    python3 tools/elm327_emulator.py --chip v15 --vehicle toyota
    python3 tools/elm327_emulator.py --chip v21 --vehicle ev --port 35000
    python3 tools/elm327_emulator.py --chip stn --vehicle obd2

Chips
  genuine  ELM327 v1.4b behaviour (full command set)
  v15      "ELM327 v1.5" clone, PIC18F25K80-class: full command set, slightly slower
  v21      stripped "ELM327 v2.1" clone: no ATIB96/ATIIA/ATKW/ATCRA/ATFCSx/ATPC/ATWM,
           ignores ATE0 the first time, sprinkles NUL bytes
  stn      OBDLink-style STN2120: answers STI/STDI

Vehicles
  lc100    as logged on a real 2003 HDJ100 (KW E9 8F): same init, but only Mode 01/03 on
           header 8L 13 F0 (L = data length) answers; Mode 21, 3E and every other header get NO DATA.
  toyota   1HD-FTE-like K-Line ECU: answers only ATSP4 + ATIB96 + ATIIA13 (+ ATKW0, because its
           key bytes are non-standard) with header 81 13 F1 (or 82 13 F0). Ignores 01 00.
           Drops the session after 5 s without traffic (P3max) -> NO DATA until re-init.
  obd2     CAN 11-bit 500k petrol car: Mode 01, 03 (two DTCs), 04, 09 02 VIN (multi-frame)
  ev       CAN 11-bit 500k EV: BMS at 7E4/7EC answers 22 01 01 (multi-frame) and 22 01 05
"""
from __future__ import annotations

import argparse
import math
import random
import socket
import socketserver
import sys
import threading
import time

TOYOTA_KB = (0xD0, 0x8F)   # deliberately odd KW1 so ATKW1 (default) rejects the init


def hx(bs):
    return " ".join("%02X" % b for b in bs)


class Adapter:
    def __init__(self, chip: str, vehicle: str, verbose: bool):
        self.chip, self.vehicle, self.verbose = chip, vehicle, verbose
        self.t0 = time.time()
        self.rnd = random.Random(1)
        self.reset()

    # ------------------------------------------------------------------ state
    def reset(self):
        self.echo, self.linefeeds, self.spaces, self.headers = True, False, True, False
        self.protocol, self.iso_baud, self.iia, self.kw_check = "0", 10, 0x33, True
        self.header = None
        self.kline_up = False
        self.last_bus = 0.0
        self.e0_ignored_once = False
        self.searching_done = False

    @property
    def unsupported(self):
        if self.chip == "v21":
            return ("ATIB", "ATIIA", "ATKW", "ATCRA", "ATFCSH", "ATFCSD", "ATFCSM", "ATPC", "ATWM", "ATSW", "ATCF", "ATCM")
        return ()

    # ------------------------------------------------------------------ helpers
    def fmt(self, bs):
        return hx(bs) if self.spaces else "".join("%02X" % b for b in bs)

    def can_lines(self, cid: str, payload):
        frames = []
        if len(payload) <= 7:
            frames.append([len(payload)] + payload + [0xAA] * (7 - len(payload)))
        else:
            frames.append([0x10 | (len(payload) >> 8), len(payload) & 0xFF] + payload[:6])
            rest, seq = payload[6:], 1
            while rest:
                chunk, rest = rest[:7], rest[7:]
                frames.append([0x20 | seq] + chunk + [0xAA] * (7 - len(chunk)))
                seq = (seq + 1) & 0x0F
        if self.headers:
            return [cid + (" " if self.spaces else "") + self.fmt(f) for f in frames]
        if len(payload) <= 7:
            return [self.fmt(payload)]
        out = ["%03X" % len(payload)]
        for i, f in enumerate(frames):
            out.append("%X: %s" % (i, self.fmt(f[2:] if i == 0 else f[1:])))
        return out

    # ------------------------------------------------------------------ monitor (ATMA / ATMR / ATMT)
    def is_monitor(self, cmd: str) -> bool:
        return cmd in ("ATMA",) or (cmd.startswith(("ATMR", "ATMT")) and len(cmd) == 6)

    def monitor_frames(self, tick: int):
        """Frames seen on the bus during one 20 ms tick. K-Line is request/response: with no other
        tester talking, a real Land Cruiser bus is silent, so the Toyota emulation emits nothing."""
        if self.vehicle in ("toyota", "lc100"):
            return []
        t = time.time() - self.t0
        out = []

        def frame(cid, data):
            return (cid + (" " if self.spaces else "") if self.headers else "") + self.fmt(data)

        if self.vehicle == "obd2":
            rpm = int((800 + 400 * abs(((t * 0.3) % 2) - 1)) * 4)
            speed = int(40 + 20 * abs(((t * 0.1) % 2) - 1))
            out.append(frame("0C9", [0x80, rpm >> 8, rpm & 0xFF, 0x00, 0x00, 0x00, 0x00, 0x00]))      # 50 Hz
            if tick % 5 == 0:
                out.append(frame("3E9", [speed, 0x00, speed, 0x00, tick & 0xFF, 0x00, 0x00, 0x00]))
            if tick % 50 == 0:
                out.append(frame("4C1", [0x00, 0x00, 0x82, 0x00, 0x00, 0x1E, 0x00, 0x00]))           # constant
        else:
            cur = int(500 + 300 * abs(((t * 0.5) % 2) - 1))
            out.append(frame("2D5", [cur >> 8, cur & 0xFF, 0x0F, 0x3C, 0x00, 0x00, 0x00, tick & 0x0F]))
            if tick % 25 == 0:
                out.append(frame("5D7", [0x9C, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]))
        return out

    def kline_line(self, src, payload):
        b = [0x80 | len(payload), 0xF1, src] + payload
        b.append(sum(b) & 0xFF)
        return self.fmt(b if self.headers else payload)

    # ------------------------------------------------------------------ command dispatch
    def handle(self, raw: str):
        cmd = raw.strip().upper().replace(" ", "")
        if not cmd:
            return []
        time.sleep(0.004 if self.chip == "stn" else 0.012 if self.chip == "v15" else 0.02)
        if cmd.startswith("AT"):
            return self.at(cmd[2:], cmd)
        if cmd.startswith("ST"):
            if self.chip != "stn":
                return ["?"]
            if cmd in ("STI",):
                return ["STN2120 r5.6.5"]
            if cmd == "STDI":
                return ["OBDLink MX+ r1.2"]
            return ["?"]
        if all(c in "0123456789ABCDEF" for c in cmd) and len(cmd) % 2 == 0:
            return self.request([int(cmd[i:i + 2], 16) for i in range(0, len(cmd), 2)])
        return ["?"]

    def at(self, body: str, full: str):
        if any(full.startswith(u) for u in self.unsupported):
            return ["?"]
        ok = ["OK"]
        if body in ("Z", "WS"):
            self.reset()
            time.sleep(0.6 if self.chip == "v21" else 0.3)
            return ["", "ELM327 v" + {"genuine": "1.4b", "v15": "1.5", "v21": "2.1", "stn": "1.4b"}[self.chip]]
        if body == "D":
            self.reset(); return ok
        if body == "I":
            return ["ELM327 v" + {"genuine": "1.4b", "v15": "1.5", "v21": "2.1", "stn": "1.4b"}[self.chip]]
        if body == "@1":
            return ["OBDII to RS232 Interpreter"] if self.chip != "v21" else ["?"]
        if body in ("E0", "E1"):
            if body == "E0" and self.chip == "v21" and not self.e0_ignored_once:
                self.e0_ignored_once = True     # quirk: first ATE0 is acknowledged but ignored
                return ok
            self.echo = body == "E1"; return ok
        if body in ("L0", "L1"):
            self.linefeeds = body == "L1"; return ok
        if body in ("S0", "S1"):
            self.spaces = body == "S1"; return ok
        if body in ("H0", "H1"):
            self.headers = body == "H1"; return ok
        if body.startswith("SP") or body.startswith("TP"):
            p = body[2:].lstrip("A") or "0"
            self.protocol, self.kline_up, self.searching_done = p, False, False
            return ok
        if body.startswith("IB"):
            v = body[2:]
            if v not in ("10", "96", "48"):
                return ["?"]
            self.iso_baud = int(v); return ok
        if body.startswith("IIA"):
            self.iia = int(body[3:], 16); return ok
        if body.startswith("SH"):
            self.header = body[2:]; return ok
        if body in ("KW0", "KW1"):
            self.kw_check = body == "KW1"; return ok
        if body == "KW":
            kb = (0xE9, 0x8F) if self.vehicle == "lc100" else TOYOTA_KB
            return ["1:%02X 2:%02X" % kb] if self.kline_up else ["NO DATA"]
        if body == "PC":
            self.kline_up = False; return ok
        if body in ("DP",):
            return [{"4": "ISO 14230-4 (KWP 5BAUD)", "3": "ISO 9141-2", "5": "ISO 14230-4 (KWP FAST)",
                     "6": "ISO 15765-4 (CAN 11/500)"}.get(self.protocol, "AUTO")]
        if body == "DPN":
            return [("A" if self.searching_done else "") + self.protocol]
        if body == "RV":
            return ["%.1fV" % (12.4 + 0.2 * math.sin(time.time()))]
        if body == "SI" or body == "FI":
            return self.bus_init(fast=body == "FI")
        if body.startswith(("SW", "WM", "ST", "AT", "CAF", "CFC", "CRA", "CF", "CM", "FCSH", "FCSD", "FCSM", "AR", "M")):
            return ok
        return ["?"]

    # ------------------------------------------------------------------ vehicles
    def toyota_accepts(self, fast: bool) -> bool:
        if fast:
            return False
        return (self.protocol == "4" and self.iso_baud == 96 and self.iia == 0x13 and not self.kw_check)

    def bus_init(self, fast=False):
        if self.protocol not in ("3", "4", "5"):
            return ["?"]
        time.sleep(0.4 if fast else 2.6)   # 5-baud address byte alone is ~2 s
        if self.vehicle in ("toyota", "lc100") and self.toyota_accepts(fast):
            self.kline_up, self.last_bus = True, time.time()
            return ["BUS INIT: ...OK"]
        return ["BUS INIT: ...ERROR"]

    def request(self, req):
        t = time.time() - self.t0
        if self.vehicle in ("toyota", "lc100"):
            if self.protocol in ("0",) or self.protocol not in ("3", "4", "5"):
                return ["SEARCHING...", "UNABLE TO CONNECT"] if self.protocol == "0" else ["NO DATA"]
            if not self.kline_up:
                init = self.bus_init()
                if not self.kline_up:
                    return init
            if time.time() - self.last_bus > 5.0:   # P3max elapsed: ECU closed the session
                self.kline_up = False
                return ["NO DATA"]
            hdr = (self.header or "").upper()
            if self.vehicle == "lc100":
                # As logged on a real 2003 HDJ100: only standard OBD on header 82 13 F0 answers.
                # The format byte must carry the real data length (82 for 01 0C, 81 for 03).
                if hdr != "%02X13F0" % (0x80 | len(req)) or req[:1] not in ([0x01], [0x03]):
                    return ["NO DATA"]
                self.last_bus = time.time()
                time.sleep(0.06)
                return self.lc100_reply(req, t)
            if not (hdr.startswith("8") and hdr[2:] in ("13F1", "13F0")):
                return ["NO DATA"]
            self.last_bus = time.time()
            time.sleep(0.06)
            return self.toyota_reply(req, t)
        # CAN vehicles
        if self.protocol not in ("0", "6"):
            return ["NO DATA"] if self.protocol in ("1", "2", "7", "8", "9") else ["BUS INIT: ...ERROR"]
        out = []
        if self.protocol == "0" and not self.searching_done:
            out.append("SEARCHING...")
            self.searching_done, self.protocol = True, "6"
        time.sleep(0.02)
        if self.vehicle == "ev":
            return out + self.ev_reply(req, t)
        return out + self.obd2_reply(req, t)

    def toyota_reply(self, req, t):
        if req[:2] == [0x21, 0x01]:
            rpm = 700 + 600 * (1 + math.sin(t / 7))
            raw = int(rpm * 4)
            data = [0x61, 0x01, raw >> 8, raw & 0xFF, 40 + 82, 40 + 35, 120, 0, int(100 / 255 * 0), 125]
            return [self.kline_line(0x13, data)]
        if req[:1] == [0x21]:
            return [self.kline_line(0x13, [0x61, req[1]] + [0x00] * 8)]
        if req == [0x3E, 0x01] or req == [0x3E]:
            return [self.kline_line(0x13, [0x7E])]
        if req == [0x13]:
            return [self.kline_line(0x13, [0x53, 0x01, 0x01, 0x10])]     # P0110? -> 0110
        if req[:1] == [0x18]:
            return [self.kline_line(0x13, [0x7F, 0x18, 0x11])]
        if req[:1] == [0x14]:
            return [self.kline_line(0x13, [0x54, 0xFF, 0x00])]
        if req[:1] == [0x01]:
            return ["NO DATA"]          # M-OBD ECU ignores generic OBD
        return [self.kline_line(0x13, [0x7F, req[0], 0x11])]

    def lc100_reply(self, req, t):
        rpm = 750 + 50 * (1 + math.sin(t / 7))   # idling
        table = {
            (0x01, 0x00): [0x41, 0x00, 0x08, 0x3B, 0x00, 0x00],   # as the real ECU reports
            (0x01, 0x10): [0x41, 0x10, 0x05, 0xDC],
            (0x01, 0x05): [0x41, 0x05, 40 + 84],
            (0x01, 0x0B): [0x41, 0x0B, 101],
            (0x01, 0x0C): [0x41, 0x0C, int(rpm * 4) >> 8, int(rpm * 4) & 0xFF],
            (0x01, 0x0D): [0x41, 0x0D, 0],
            (0x01, 0x0F): [0x41, 0x0F, 40 + 30],
        }
        if req == [0x03]:
            return [self.kline_line(0x13, [0x43, 0x01, 0x10, 0x00, 0x00, 0x00, 0x00])]
        data = table.get(tuple(req[:2]))
        return [self.kline_line(0x13, data)] if data else ["NO DATA"]

    def obd2_reply(self, req, t):
        cid = "7E8"
        if (self.header or "7DF").upper() == "7E2":
            # A hybrid control ECU that only answers its own manufacturer request (learn mode).
            if req == [0x21, 0x98]:
                raw = int((12.5 + 300 + 27.68) * 100)
                return self.can_lines("7EA", [0x61, 0x98, raw >> 8, raw & 0xFF, 0x00, 0x00])
            return ["NO DATA"]
        rpm = 800 + 1500 * (1 + math.sin(t / 5)) / 2
        table = {
            (0x01, 0x00): [0x41, 0x00, 0xBE, 0x3F, 0xA8, 0x13],
            (0x01, 0x01): [0x41, 0x01, 0x82, 0x07, 0x65, 0x04],
            (0x01, 0x05): [0x41, 0x05, 40 + 88],
            (0x01, 0x0C): [0x41, 0x0C, int(rpm * 4) >> 8, int(rpm * 4) & 0xFF],
            (0x01, 0x0D): [0x41, 0x0D, int(30 + 20 * math.sin(t / 9))],
            (0x01, 0x10): [0x41, 0x10, 0x01, 0xF4],
        }
        key = tuple(req[:2])
        if key in table:
            return self.can_lines(cid, table[key])
        if req == [0x03]:
            return self.can_lines(cid, [0x43, 0x02, 0x01, 0x71, 0x04, 0x20])
        if req == [0x04]:
            return self.can_lines(cid, [0x44])
        if req == [0x09, 0x02]:
            return self.can_lines(cid, [0x49, 0x02, 0x01] + list(b"JTEBU11J105012345"))
        if req[:1] == [0x01]:
            return ["NO DATA"]
        return self.can_lines(cid, [0x7F, req[0], 0x11])

    def ev_reply(self, req, t):
        if (self.header or "7DF") not in ("7E4",):
            return ["NO DATA"]
        if req == [0x22, 0x01, 0x01]:
            d = [0xFF] * 40
            amps = 60 * math.sin(t / 6)
            volts = 360 - amps * 0.05
            d[4] = int(78 * 2)
            cur = int(amps * 10) & 0xFFFF
            d[10], d[11] = cur >> 8, cur & 0xFF
            v = int(volts * 10)
            d[12], d[13] = v >> 8, v & 0xFF
            for j in range(14, 20):
                d[j] = 24 + j % 3
            d[23], d[25] = int(4.05 * 50), int(4.01 * 50)
            return self.can_lines("7EC", [0x62, 0x01, 0x01] + d)
        if req == [0x22, 0x01, 0x05]:
            d = [0x00] * 40
            d[25], d[26] = (965 >> 8), 965 & 0xFF
            d[31] = 160
            return self.can_lines("7EC", [0x62, 0x01, 0x05] + d)
        if req[:1] == [0x3E]:
            return self.can_lines("7EC", [0x7E, 0x00])
        if req[:2] == [0x19, 0x02]:
            return self.can_lines("7EC", [0x59, 0x02, 0xFF])
        return self.can_lines("7EC", [0x7F, req[0], 0x31])


class Handler(socketserver.BaseRequestHandler):
    def handle(self):
        a: Adapter = self.server.adapter
        a.reset()
        buf = b""
        print(f"[emu] client {self.client_address} connected ({a.chip}, {a.vehicle})")
        self.request.sendall(b"\r\r>")
        while True:
            try:
                data = self.request.recv(1024)
            except ConnectionError:
                break
            if not data:
                break
            buf += data
            while b"\r" in buf:
                line, buf = buf.split(b"\r", 1)
                text = line.decode(errors="replace").strip()
                cmd = text.upper().replace(" ", "")
                if a.is_monitor(cmd) and not any(cmd.startswith(u) for u in a.unsupported):
                    buf = self.monitor(a, text)
                    continue
                lines = a.handle(text) if text else []
                eol = "\r\n" if a.linefeeds else "\r"
                out = ""
                if a.echo:
                    out += text + eol
                out += eol.join(lines) + eol + eol + ">"
                payload = out.encode()
                if a.chip == "v21" and a.rnd.random() < 0.2:
                    payload = b"\x00" + payload          # quirk: stray NUL bytes
                if a.verbose:
                    print(f"[emu] {text!r} -> {lines}")
                self.request.sendall(payload)
        print("[emu] client disconnected")


    def monitor(self, a, text):
        """Streams bus frames until any byte arrives (as a real ELM327 does), then STOPPED + prompt."""
        eol = "\r\n" if a.linefeeds else "\r"
        if a.echo:
            self.request.sendall((text + eol).encode())
        self.request.settimeout(0.02)
        tick = 0
        leftover = b""
        try:
            while True:
                try:
                    data = self.request.recv(1024)
                    if not data:
                        return b""
                    leftover = data.split(b"\r", 1)[1] if b"\r" in data else b""   # the stop byte is swallowed
                    break
                except socket.timeout:
                    pass
                lines = a.monitor_frames(tick)
                if lines:
                    self.request.sendall((eol.join(lines) + eol).encode())
                tick += 1
        finally:
            self.request.settimeout(None)
        self.request.sendall(("STOPPED" + eol + eol + ">").encode())
        return leftover


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


def serve(chip, vehicle, host="0.0.0.0", port=35000, verbose=False):
    srv = Server((host, port), Handler)
    srv.adapter = Adapter(chip, vehicle, verbose)
    return srv


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--chip", choices=["genuine", "v15", "v21", "stn"], default="v15")
    ap.add_argument("--vehicle", choices=["toyota", "lc100", "obd2", "ev"], default="toyota")
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=35000)
    ap.add_argument("-v", "--verbose", action="store_true")
    args = ap.parse_args(argv)
    srv = serve(args.chip, args.vehicle, args.host, args.port, args.verbose)
    print(f"ELM327 emulator ({args.chip}, {args.vehicle}) on {args.host}:{args.port}")
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
