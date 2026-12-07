import XCTest
@testable import OBDKit

final class ParsingTests: XCTestCase {
    func testReplyClassification() {
        let r = ELMReply(lines: ["SEARCHING...", "7E8 06 41 00 BE 3F A8 13 00"])
        XCTAssertEqual(r.info, ["SEARCHING..."])
        XCTAssertEqual(r.dataLines.count, 1)
        XCTAssertNil(r.status)
        XCTAssertEqual(ELMReply(lines: ["BUS INIT: ...ERROR"]).status, .busInitError)
        XCTAssertTrue(ELMReply(lines: ["BUS INIT: ...OK"]).isOK)
        XCTAssertEqual(ELMReply(lines: ["41 0C 1A F8 <DATA ERROR"]).status, .dataError)
        XCTAssertEqual(ELMReply(lines: ["ERR94"]).status, .internalError("ERR94"))
    }

    func testEchoRemovalForClonesIgnoringATE0() {
        XCTAssertEqual(ELMCommandChannel.splitLines("ATE0\rOK\r\r", echo: "ATE0"), ["OK"])
        XCTAssertEqual(ELMCommandChannel.splitLines("21 01\r83 F1 13 61 01 00 F9\r", echo: "2101"),
                       ["83 F1 13 61 01 00 F9"])
    }

    func testStaleReplyDetection() {
        // Connect greeting ("\r\r>") arriving after ATZ was sent.
        XCTAssertTrue(ELMCommandChannel.isStale("\r\r", command: "ATZ", previous: nil))
        // Late reply to the previous command (echo of the wrong command).
        XCTAssertTrue(ELMCommandChannel.isStale("ATZ\rELM327 v2.1", command: "ATE0", previous: "ATZ"))
        XCTAssertFalse(ELMCommandChannel.isStale("ATE0\rOK", command: "ATE0", previous: "ATZ"))
        XCTAssertFalse(ELMCommandChannel.isStale("OK", command: "ATE0", previous: "ATZ"))
        // Repeating the same request is legitimate.
        XCTAssertFalse(ELMCommandChannel.isStale("21 01\r83 F1 13 61 01 00 F9", command: "21 01", previous: "21 01"))
    }

    func testKLineChecksumAndLength() {
        var b: [UInt8] = [0x84, 0xF1, 0x13, 0x61, 0x01, 0x0A, 0x8C]
        b.append(b.reduce(0, &+))
        var issues: [String] = []
        let m = FrameParser.messages(from: [Hex.string(b)], bus: .kLine, headersOn: true, issues: &issues)
        XCTAssertEqual(m, [ECUMessage(source: "13", payload: [0x61, 0x01, 0x0A, 0x8C])])
        XCTAssertTrue(issues.isEmpty)
    }

    func testISOTPWithSpacesOff() {
        var issues: [String] = []
        let m = FrameParser.messages(from: ["7EC100B6201010102", "7EC21030405060708AA"],
                                     bus: .can11, headersOn: true, issues: &issues)
        XCTAssertEqual(m.first?.source, "7EC")
        XCTAssertEqual(m.first?.payload, [0x62, 0x01, 0x01, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
    }

    func testISOTPSequenceError() {
        var a = ISOTPAssembler()
        a.push(id: "7EC", frame: [0x10, 0x10, 1, 2, 3, 4, 5, 6])
        a.push(id: "7EC", frame: [0x22, 7, 8, 9, 10, 11, 12, 13])
        XCTAssertTrue(a.completed.isEmpty)
        XCTAssertFalse(a.errors.isEmpty)
    }

    func testHeaderlessMultiFrame() {
        var issues: [String] = []
        let m = FrameParser.messages(from: ["014", "0: 49 02 01 31 44 34", "1: 47 50 30 30 52 35 35", "2: 42 31 32 33 34 35 36"],
                                     bus: .can11, headersOn: false, issues: &issues)
        XCTAssertEqual(m.first?.payload.count, 0x14)
    }

    func testResponseMatcherAndNRC() {
        let msgs = [ECUMessage(source: "7EC", payload: [0x7F, 0x22, 0x78]),
                    ECUMessage(source: "7EC", payload: [0x62, 0x01, 0x01, 0xAA])]
        let r = ResponseMatcher.match(request: [0x22, 0x01, 0x01], echoBytes: 2, messages: msgs)
        XCTAssertEqual(try r.get().data, [0xAA])
        let n = ResponseMatcher.match(request: [0x22, 0x01, 0x05], echoBytes: 2, messages: [msgs[0]])
        XCTAssertEqual(n, .failure(.negative(NegativeResponse(service: 0x22, code: 0x78))))
    }

    func testDTCDecoding() {
        XCTAssertEqual(DiagnosticTroubleCode.sae(0x01, 0x71), "P0171")
        XCTAssertEqual(DiagnosticTroubleCode.sae(0xC1, 0x00), "U0100")
        let can = DTCDecoder.decode(.obd03, payload: [0x43, 0x02, 0x01, 0x71, 0x04, 0x20], ecu: "7E8", canFraming: true)
        XCTAssertEqual(can.map(\.code), ["P0171", "P0420"])
        let kwp = DTCDecoder.decode(.kwp18, payload: [0x58, 0x01, 0x01, 0x10, 0xE0], ecu: "13", canFraming: false)
        XCTAssertEqual(kwp.first?.code, "P0110")
        XCTAssertEqual(kwp.first?.status, 0xE0)
        let uds = DTCDecoder.decode(.uds19, payload: [0x59, 0x02, 0xFF, 0x0A, 0x80, 0x1C, 0x09], ecu: "7EC", canFraming: true)
        XCTAssertEqual(uds.first?.code, "P0A80-1C")
    }

    func testSettingsMirror() {
        var s = ELMSettings()
        s.apply("ATH1"); s.apply("AT SH 7E4"); s.apply("ATCRA 7EC")
        XCTAssertEqual(s.header, "7E4")
        XCTAssertEqual(s.receiveFilter, "7EC")
        XCTAssertTrue(s.headersOn)
        XCTAssertEqual(s.apply("ATSPA6"), .busInvalidated)
        XCTAssertEqual(s.protocolNumber, "6")
        XCTAssertEqual(s.apply("ATZ"), .adapterReset)
        XCTAssertNil(s.header)
    }

    func testKeyBytes() {
        let kb = KeyBytes.parse("1:D0 2:8F")
        XCTAssertEqual(kb, KeyBytes(kw1: 0xD0, kw2: 0x8F))
        XCTAssertEqual(kb?.interpretation, "ISO 14230-4 KWP2000")
        XCTAssertEqual(KeyBytes.parse("1:08 2:08")?.interpretation, "ISO 9141-2")
    }
}
