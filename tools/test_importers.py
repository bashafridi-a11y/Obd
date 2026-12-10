"""Self-tests for the data importers:  python3 tools/test_importers.py"""
import os
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import import_community as ic  # noqa: E402
from obdformula import Formula  # noqa: E402


def reference(payload, fmt):
    """Independent OBDb `fmt` decoder (the documented Motorola-bit algorithm)."""
    bix, length = fmt.get("bix", 0), fmt["len"]
    start, end = bix // 8, (bix + length - 1) // 8
    chunk_bytes = payload[start:end + 1]
    if fmt.get("blsb"):
        chunk_bytes = list(reversed(chunk_bytes))
    chunk = 0
    for b in chunk_bytes:
        chunk = (chunk << 8) | b
    raw = (chunk >> (len(chunk_bytes) * 8 - bix % 8 - length)) & ((1 << length) - 1)
    if fmt.get("sign") and raw >> (length - 1):
        raw -= 1 << length
    return raw * fmt.get("mul", 1) / fmt.get("div", 1) + fmt.get("add", 0)


class OBDbFormulaTests(unittest.TestCase):
    PAYLOADS = [[0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC], [0xFF, 0x80, 0x01, 0x7F, 0x00, 0xFE], [0, 0, 0, 0, 0, 0]]

    def test_matches_reference_decoder_on_many_shapes(self):
        shapes = []
        for bix in range(0, 17):
            for length in (1, 3, 7, 8, 12, 16, 24):
                if (bix + length - 1) // 8 >= 6:
                    continue
                for sign in (False, True):
                    for blsb in (False, True):
                        shapes.append({"bix": bix, "len": length, "sign": sign, "blsb": blsb,
                                       "mul": 3, "div": 4, "add": -40})
        for fmt in shapes:
            f = ic.obdb_formula(fmt)
            self.assertIsNotNone(f, fmt)
            for p in self.PAYLOADS:
                self.assertAlmostEqual(Formula(f).evaluate(p), reference(p, fmt), places=6, msg=(fmt, f))

    def test_simple_forms_stay_readable(self):
        self.assertEqual(ic.obdb_formula({"bix": 8, "len": 8, "add": -40}), "B-40")
        self.assertEqual(ic.obdb_formula({"len": 16, "div": 100}), "u16(0)/100")
        self.assertEqual(ic.obdb_formula({"bix": 16, "len": 16, "blsb": True}), "u16le(2)")
        self.assertEqual(ic.obdb_formula({"bix": 8, "len": 16, "sign": True, "div": 10}), "s16(1)/10")
        self.assertEqual(ic.obdb_formula({"bix": 5, "len": 1}), "bits(A,2,1)")
        self.assertEqual(ic.obdb_formula({"len": 8, "mul": 0.00001}), "A*0.00001")
        self.assertIsNone(ic.obdb_formula({"len": 40}))


class TorqueFormulaTests(unittest.TestCase):
    def test_conversions(self):
        self.assertEqual(ic.torque_formula("INT16(A:B) * 0.25"), "(A*256+B)*0.25")
        self.assertEqual(ic.torque_formula("Int24(A,B,C)/10000"), "(A*65536+B*256+C)/10000")
        self.assertEqual(ic.torque_formula("Signed(K)*256+L"), "s8(K)*256+L")
        self.assertEqual(ic.torque_formula("{j:1}"), "bit(J,1)")
        self.assertEqual(ic.torque_formula("aa/50"), "[26]/50")
        self.assertEqual(ic.torque_formula("((an<<24)+(ao<<16))/10"), "(([39]<<24)+([40]<<16))/10")

    def test_logic_is_refused(self):
        self.assertIsNone(ic.torque_formula("{j:7}&&{j:1}"))
        self.assertIsNone(ic.torque_formula("A>100"))
        self.assertIsNone(ic.torque_formula("A==1"))


class WiCANTests(unittest.TestCase):
    def test_raw_frame_numbering(self):
        # Single frame: B0 = PCI, B1 = SID. Multi-frame: FF has 2 PCI bytes, each CF one.
        self.assertEqual(ic.wican_payload_index(3, False), 2)
        self.assertIsNone(ic.wican_payload_index(8, True))   # first consecutive-frame PCI byte
        self.assertEqual(ic.wican_payload_index(9, True), 6)
        self.assertEqual(ic.wican_payload_index(37, True), 31)  # Leaf SOC byte

    def test_formulas_match_known_positions(self):
        # Leaf 21 01: WiCAN [B37:B39]/10000 is OBDb's u24(29)/10000 (29 = 31 - 2 echo bytes).
        self.assertEqual(ic.wican_formula("[B37:B39]/10000", 2), "([29]*65536+[30]*256+[31])/10000")
        self.assertEqual(ic.wican_formula("B3-40", 2), "A-40")
        self.assertEqual(ic.wican_formula("B4:2", 3), "bit(A,2)")
        self.assertEqual(ic.wican_formula("S6", 2), "s8(D)")  # single frame: B6 = message byte 5
        self.assertIsNone(ic.wican_formula("B1", 2))  # points at the echo


class ResponseParsingTests(unittest.TestCase):
    def test_picks_the_reply_that_answers_the_request(self):
        text = "7C81009611200000001\n7C82100020000000000\n7C80361294E"
        self.assertEqual(ic.payload_from_response(text, "21 29"), [0x4E])

    def test_filters_by_reply_header(self):
        text = "7EA04622009AA\n7EB04622009BB"
        self.assertEqual(ic.payload_from_response(text, "22 20 09", "7EB"), [0xBB])

    def test_multi_frame(self):
        text = "7BB1009610100000328\n7BB2102880000049FFF"
        self.assertEqual(ic.payload_from_response(text, "21 01"), [0, 0, 3, 0x28, 0x02, 0x88, 0])  # FF declares 9 bytes


if __name__ == "__main__":
    unittest.main()
