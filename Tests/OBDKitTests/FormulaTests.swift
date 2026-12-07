import XCTest
@testable import OBDKit

/// Same vectors as tools/test_tools.py so the Python analyzer and the app agree.
final class FormulaTests: XCTestCase {
    let vectors: [(String, [UInt8], Double)] = [
        ("(A*256+B)/4", [0x1A, 0xF8], 1726),
        ("((A*256)+B)/4", [0x0B, 0xB8], 750),
        ("u16(0)/4", [0x0B, 0xB8], 750),
        ("A-40", [0x7B], 83),
        ("s16(0)/10", [0xFF, 0x9C], -10),
        ("s16le(0)", [0x9C, 0xFF], -100),
        ("u16le(0)", [0x34, 0x12], 0x1234),
        ("s8(A)", [0xF6], -10),
        ("bit(A,3)", [0b0000_1000], 1),
        ("bits(A,4,4)", [0xA5], 0xA),
        ("[2]*2", [0, 0, 21], 42),
        ("A & 0x0F | 0x10", [0xF3], 0x13),
        ("1 << 4 >> 2", [], 4),
        ("-A + ~0 + 1", [5], -5),
        ("(A-128)*100/128", [0x80], 0),
        ("round(A/3, 2)", [10], 3.33),
        ("max(A, B, 7)", [3, 9], 9),
        ("u24(0)", [1, 2, 3], 0x010203),
        ("{v}*{i}/1000", [], 36),
    ]

    func testVectors() throws {
        for (src, bytes, want) in vectors {
            let v = try Formula(src).evaluate(bytes: bytes, named: ["v": 360, "i": 100])
            XCTAssertEqual(v, want, accuracy: 1e-6, src)
        }
    }

    func testErrors() {
        XCTAssertThrowsError(try Formula("A+"))
        XCTAssertThrowsError(try Formula("foo(1)"))
        XCTAssertThrowsError(try Formula("B").evaluate(bytes: [1])) { e in
            XCTAssertEqual(e as? FormulaError, .byteOutOfRange(1, available: 1))
        }
        XCTAssertThrowsError(try Formula("A/0").evaluate(bytes: [1]))
    }

    func testStaticAnalysis() throws {
        XCTAssertEqual(try Formula("u16(12)/10").maxByteIndex, 13)
        XCTAssertEqual(try Formula("{a}-{b}").referencedSignals, ["a", "b"])
    }

    func testBundledProfilesLoadAndCompile() throws {
        let profiles = ProfileStore.bundledProfiles()
        XCTAssertEqual(Set(profiles.map(\.family)), [.toyotaMOBD, .obd2, .udsEV])
        let toyota = try XCTUnwrap(profiles.first { $0.family == .toyotaMOBD })
        XCTAssertEqual(toyota.kLineProbe?.initAddresses, ["13", "10", "01"])
        for p in profiles {
            for s in p.requests.flatMap({ $0.signals ?? [] }) + (p.derived ?? []) {
                XCTAssertNoThrow(try Formula(s.formula), "\(p.id).\(s.id)")
            }
        }
    }
}
