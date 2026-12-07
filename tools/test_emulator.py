"""End-to-end tests against the ELM327 emulator.

The small client below mirrors the Swift engine's algorithms (prompt framing, echo
removal, NUL stripping, AdapterProfiler feature probing, ToyotaKLineInitializer plan) so the
protocol logic is exercised against genuine / v1.5 / stripped v2.1 / STN behaviour.

    python3 tools/test_emulator.py
"""
import os
import socket
import sys
import threading
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import elm327_emulator as emu  # noqa: E402
import obd_log_analyzer as an  # noqa: E402

# Same list/order as AdapterCapabilities.Feature.probed (Swift).
FEATURES = ["ATIB96", "ATIIA33", "ATKW0", "ATSW92", "ATWM686AF10100", "ATCRA", "ATCF7E8", "ATFCSH7E0",
            "ATFCSD300000", "ATFCSM0", "ATCAF1", "ATAT1", "ATS0", "ATH1", "ATPC", "ATDPN", "ATRV"]
CORE = {"ATIB96", "ATIIA33", "ATKW0", "ATCRA", "ATFCSH7E0", "ATFCSD300000", "ATFCSM0", "ATPC"}


class Client:
    def __init__(self, port):
        self.s = socket.create_connection(("127.0.0.1", port), timeout=15)
        self.buf = b""
        self._read_prompt(5)  # initial prompt

    def _read_prompt(self, timeout):
        self.s.settimeout(timeout)
        while b">" not in self.buf:
            self.buf += self.s.recv(4096)
        text, self.buf = self.buf.split(b">", 1)
        return text.replace(b"\x00", b"").decode()

    def send(self, cmd, timeout=5):
        self.s.sendall((cmd + "\r").encode())
        text = self._read_prompt(timeout)
        lines = [l.strip() for l in text.replace("\n", "\r").split("\r") if l.strip()]
        if lines and lines[0].replace(" ", "").upper() == cmd.replace(" ", "").upper():
            lines = lines[1:]          # echo removal (clones ignoring ATE0)
        return lines

    def profile(self):
        self.send("ATE0")
        banner = " ".join(self.send("ATI"))
        stn = self.send("STI")
        unsupported = {f for f in FEATURES if self.send(f) == ["?"]}
        if "ATCRA" not in unsupported:
            unsupported.discard("ATCF7E8")
        self.send("ATD"); self.send("ATE0")
        chip = "stn" if stn != ["?"] else ("full" if not CORE & unsupported else "stripped")
        return banner, chip, unsupported

    def kline_probe(self, unsupported, protocols=("4", "3", "5"), bauds=("96", "10"),
                    addresses=("13", "10", "01"), headers=("81 13 F1", "82 13 F0", "68 6A F1")):
        """Mirror of ToyotaKLineInitializer.plan()/run(). Returns (attempt, keybytes, payload, n_inits)."""
        self.send("ATH1")
        bauds = [b for b in bauds if not (b == "96" and "ATIB96" in unsupported)]
        addrs = addresses if "ATIIA33" not in unsupported else addresses[:1]
        plan = []
        for p in protocols:
            for b in bauds:
                if p == "5":
                    plan += [((p, b, None, h), [h]) for h in headers]
                else:
                    plan += [((p, b, a, headers[0]), list(headers)) for a in addrs]
        inits = 0
        for (p, b, a, h0), hs in plan:
            self.send("ATPC"); self.send("ATSP" + p)
            if "ATIB96" not in unsupported or b != "96":
                self.send("ATIB" + b)
            if a and "ATIIA33" not in unsupported:
                self.send("ATIIA" + a)
            if "ATKW0" not in unsupported:
                self.send("ATKW0")
            self.send("ATSW00"); self.send("ATSTFF"); self.send("ATSH " + h0)
            inits += 1
            r = " ".join(self.send("ATFI" if p == "5" else "ATSI", timeout=15))
            if "?" not in r and ("ERROR" in r or "OK" not in r):
                continue
            kb = " ".join(self.send("ATKW"))
            for h in hs:
                if h != h0:
                    self.send("ATSH " + h)
                lines = self.send("21 01", timeout=15)
                for src, payload in an.messages(lines, "kline", True):
                    if payload[:2] == [0x61, 0x01]:
                        return (p, b, a, h), kb, payload, inits
        return None, None, None, inits


class EmulatorCase(unittest.TestCase):
    servers = []

    @classmethod
    def start(cls, chip, vehicle):
        srv = emu.serve(chip, vehicle, "127.0.0.1", 0)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        cls.servers.append(srv)
        return Client(srv.server_address[1])

    @classmethod
    def tearDownClass(cls):
        for s in cls.servers:
            s.shutdown()
            s.server_close()


class AdapterProfilingTests(EmulatorCase):
    def test_v15_is_full_featured(self):
        banner, chip, unsupported = self.start("v15", "obd2").profile()
        self.assertIn("v1.5", banner)
        self.assertEqual(chip, "full")
        self.assertEqual(unsupported, set())

    def test_v21_is_stripped(self):
        banner, chip, unsupported = self.start("v21", "obd2").profile()
        self.assertIn("v2.1", banner)
        self.assertEqual(chip, "stripped")
        self.assertTrue({"ATIB96", "ATKW0", "ATCRA", "ATFCSH7E0"} <= unsupported)

    def test_stn_detected(self):
        _, chip, _ = self.start("stn", "obd2").profile()
        self.assertEqual(chip, "stn")


class ToyotaKLineTests(EmulatorCase):
    def test_autoprobe_locks_on_v15(self):
        c = self.start("v15", "toyota")
        _, _, unsupported = c.profile()
        attempt, kb, payload, inits = c.kline_probe(unsupported)
        self.assertEqual(attempt, ("4", "96", "13", "81 13 F1"))
        self.assertIn("1:D0", kb)
        self.assertEqual(payload[:2], [0x61, 0x01])
        self.assertEqual(inits, 1)
        # Standard discovery must not be used on this ECU: it ignores 01 00.
        self.assertEqual(c.send("01 00"), ["NO DATA"])

    def test_autoprobe_cycles_addresses_after_bus_init_error(self):
        c = self.start("genuine", "toyota")
        _, _, unsupported = c.profile()
        attempt, _, _, inits = c.kline_probe(unsupported, addresses=("01", "10", "13"))
        self.assertEqual(attempt[2], "13")
        self.assertEqual(inits, 3)

    def test_stripped_clone_cannot_reach_9600_baud_ecu(self):
        c = self.start("v21", "toyota")
        _, _, unsupported = c.profile()
        attempt, _, _, inits = c.kline_probe(unsupported, protocols=("4",), addresses=("13",))
        self.assertIsNone(attempt)     # app must report "adapter lacks ATIB96 / ATKW0"
        self.assertEqual(inits, 1)     # 96-baud attempts were skipped, only 10400 tried

    def test_p3_timeout_needs_keepalive(self):
        c = self.start("v15", "toyota")
        _, _, unsupported = c.profile()
        c.kline_probe(unsupported)
        # Heartbeat inside P3 keeps it alive...
        for _ in range(2):
            time.sleep(1.5)
            self.assertNotEqual(c.send("3E 01"), ["NO DATA"])
        # ...silence beyond P3max drops it.
        self.servers[-1].adapter.last_bus -= 6
        self.assertEqual(c.send("21 01"), ["NO DATA"])


class CANTests(EmulatorCase):
    def test_ev_multiframe_reassembly_spaces_off(self):
        c = self.start("v15", "ev")
        for cmd in ("ATE0", "ATS0", "ATH1", "ATSP6", "ATSH7E4", "ATCRA7EC"):
            c.send(cmd)
        lines = c.send("220101")
        self.assertGreater(len(lines), 3)
        msgs = an.messages(lines, "can11", True)
        src, data = an.positive_data("22 01 01", msgs)
        self.assertEqual(src, "7EC")
        self.assertEqual(len(data), 40)
        self.assertEqual(data[4], 156)  # SoC 78 % * 2

    def test_atma_streams_until_any_byte(self):
        c = self.start("v15", "obd2")
        for cmd in ("ATE0", "ATH1", "ATSP6"):
            c.send(cmd)
        c.s.sendall(b"ATMA\r")
        time.sleep(0.3)
        c.s.sendall(b"\r")
        text = c._read_prompt(5)
        lines = [l.strip() for l in text.split("\r") if l.strip()]
        self.assertEqual(lines[-1], "STOPPED")
        self.assertTrue(any(l.startswith("0C9") for l in lines))
        self.assertEqual(c.send("ATI"), ["ELM327 v1.5"])    # back in command mode

    def test_obd2_auto_search_and_vin(self):
        c = self.start("v21", "obd2")
        for cmd in ("ATE0", "ATH1", "ATSP0"):
            c.send(cmd)
        first = c.send("01 00", timeout=15)
        self.assertEqual(first[0], "SEARCHING...")
        self.assertEqual(c.send("ATDPN"), ["A6"])
        msgs = an.messages(c.send("09 02"), "can11", True)
        vin = bytes(msgs[0][1][3:]).decode()
        self.assertEqual(vin, "JTEBU11J105012345")


if __name__ == "__main__":
    unittest.main(verbosity=2)
