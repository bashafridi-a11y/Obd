"""Self-tests for the Python tooling:  python3 -m unittest tools/test_tools.py  (or run directly)."""
import json
import os
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import obd_log_analyzer as an  # noqa: E402
from obdformula import Formula, FormulaError  # noqa: E402

PROFILES = os.path.join(HERE, "..", "Sources", "OBDKit", "Resources", "Profiles")

# Shared vectors: Tests/OBDKitTests/FormulaTests.swift asserts the same values.
VECTORS = [
    ("(A*256+B)/4", [0x1A, 0xF8], 1726.0),
    ("((A*256)+B)/4", [0x0B, 0xB8], 750.0),
    ("u16(0)/4", [0x0B, 0xB8], 750.0),
    ("A-40", [0x7B], 83.0),
    ("s16(0)/10", [0xFF, 0x9C], -10.0),
    ("s16le(0)", [0x9C, 0xFF], -100.0),
    ("u16le(0)", [0x34, 0x12], 0x1234),
    ("s8(A)", [0xF6], -10.0),
    ("bit(A,3)", [0b00001000], 1.0),
    ("bits(A,4,4)", [0xA5], 0xA),
    ("[2]*2", [0, 0, 21], 42.0),
    ("A & 0x0F | 0x10", [0xF3], 0x13),
    ("1 << 4 >> 2", [], 4.0),
    ("-A + ~0 + 1", [5], -5.0),
    ("(A-128)*100/128", [0x80], 0.0),
    ("round(A/3, 2)", [10], 3.33),
    ("max(A, B, 7)", [3, 9], 9.0),
    ("u24(0)", [1, 2, 3], 0x010203),
    ("{v}*{i}/1000", [], 36.0),
]


class FormulaTests(unittest.TestCase):
    def test_vectors(self):
        for src, data, want in VECTORS:
            with self.subTest(src=src):
                got = Formula(src).evaluate(data, {"v": 360.0, "i": 100.0})
                self.assertAlmostEqual(got, want, places=6)

    def test_errors(self):
        with self.assertRaises(FormulaError):
            Formula("A+").evaluate([1])
        with self.assertRaises(FormulaError):
            Formula("B").evaluate([1])
        with self.assertRaises(FormulaError):
            Formula("foo(1)")
        with self.assertRaises(FormulaError):
            Formula("A/0").evaluate([1])

    def test_all_profile_formulas_compile(self):
        for name in os.listdir(PROFILES):
            if not name.endswith(".json"):
                continue
            p = json.load(open(os.path.join(PROFILES, name)))
            for r in p["requests"]:
                for s in r.get("signals", []):
                    Formula(s["formula"])
            for s in p.get("derived", []):
                Formula(s["formula"])


class FrameTests(unittest.TestCase):
    def test_kline_checksum_and_length(self):
        b = [0x84, 0xF1, 0x13, 0x61, 0x01, 0x0A, 0x8C]
        b.append(sum(b) & 0xFF)
        src, data, ok = an.kline_message(b)
        self.assertEqual((src, data, ok), ("13", [0x61, 0x01, 0x0A, 0x8C], True))

    def test_iso9141_header(self):
        b = [0x48, 0x6B, 0x10, 0x41, 0x0C, 0x1A, 0xF8]
        b.append(sum(b) & 0xFF)
        self.assertEqual(an.kline_message(b)[1], [0x41, 0x0C, 0x1A, 0xF8])

    def test_isotp_multiframe(self):
        lines = ["7EC 10 0B 62 01 01 01 02 03", "7EC 21 04 05 06 07 08 AA AA"]
        msgs = an.messages(lines)
        self.assertEqual(msgs, [("7EC", [0x62, 0x01, 0x01, 1, 2, 3, 4, 5, 6, 7, 8])])
        self.assertEqual(an.positive_data("22 01 01", msgs), ("7EC", [1, 2, 3, 4, 5, 6, 7, 8]))

    def test_isotp_sequence_error(self):
        tp = an.ISOTP()
        tp.push("7EC", [0x10, 0x10, 1, 2, 3, 4, 5, 6])
        tp.push("7EC", [0x22, 7, 8, 9, 10, 11, 12, 13])
        self.assertEqual(tp.completed, [])
        self.assertTrue(tp.errors)


class AnalyzerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.log = an.parse_log(an.synth(120))

    def fits(self, cmd):
        s = next(x for x in an.collect_series(self.log, "auto", True) if x.command == cmd)
        return {k: v[0][2] for k, v in an.fit_refs(s, self.log.refs, 0.5).items()}, s

    def test_recovers_toyota_formulas(self):
        fits, s = self.fits("21 01")
        self.assertEqual(fits["engine_rpm"], "u16(0)/4")
        self.assertEqual(fits["coolant"], "C-40")
        classes = [an.classify_byte([d[i] for d in s.data]) for i in range(9)]
        self.assertEqual(classes[3:6], ["flags", "counter", "const"])

    def test_recovers_ev_formulas(self):
        fits, _ = self.fits("22 01 01")
        self.assertEqual(fits["hv_current"], "s16(10)/10")
        self.assertEqual(fits["hv_voltage"], "u16(12)/10")
        self.assertEqual(fits["soc"], "E/2")

    def test_endianness_hint(self):
        out = open(os.devnull, "w")
        rep = an.analyze(self.log, "auto", True, 0.5, out=out)
        hints = " ".join(rep["21 01@13"]["hints"])
        self.assertIn("little-endian 16-bit", hints)
        self.assertIn("s8(G)", hints)

    def test_decode_with_ev_profile(self):
        prof = json.load(open(os.path.join(PROFILES, "generic-ev-uds-bms.json")))
        rows = an.decode(self.log, prof, "auto", True, out=open(os.devnull, "w"))
        self.assertTrue(rows)
        vals = rows[0][2]
        self.assertIn("hv_power", vals)

    def test_plain_transcript_import(self):
        log = an.parse_log(">01 0C\n41 0C 1A F8\n# REF rpm=1726\n")
        self.assertEqual(log.exchanges[0].command, "01 0C")
        self.assertEqual(an.positive_data("01 0C", an.messages(log.exchanges[0].rx_lines, headers=False)),
                         ("?", [0x1A, 0xF8]))


if __name__ == "__main__":
    unittest.main()
