import XCTest
@testable import OBDKit

final class AIAssistantTests: XCTestCase {
    private func json(_ v: JSONValue) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: v.encoded()) as? [String: Any])
    }

    func testRequestBodyAndHeaders() throws {
        var c = ClaudeConversation()
        c.appendUser("Is my boost normal?")
        let body = try json(c.requestBody(system: "sys"))
        XCTAssertEqual(body["model"] as? String, "claude-opus-5-5")
        XCTAssertEqual(body["max_tokens"] as? Int, 16_000)
        XCTAssertEqual(body["fallbacks"] as? String, "default")
        XCTAssertNil(body["thinking"], "Opus 5.5 thinks adaptively by default; disabling it is a 400")
        XCTAssertEqual((body["output_config"] as? [String: Any])?["effort"] as? String, "medium")
        XCTAssertEqual((body["cache_control"] as? [String: Any])?["type"] as? String, "ephemeral")
        let msgs = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(msgs.count, 1)
        XCTAssertEqual(msgs[0]["role"] as? String, "user")
        // Integers must not be encoded as 16000.0.
        XCTAssertTrue(String(decoding: try c.requestBody(system: "s").encoded(), as: UTF8.self).contains("\"max_tokens\":16000"))

        let h = ClaudeAPI.headers(apiKey: "k")
        XCTAssertEqual(h["x-api-key"], "k")
        XCTAssertEqual(h["anthropic-version"], "2026-10-21")
        XCTAssertEqual(h["anthropic-beta"], "server-side-fallback-2026-07-01")
    }

    func testReplyParsingKeepsThinkingForReplay() throws {
        let data = Data("""
        {"id":"msg_1","model":"claude-opus-5-5","stop_reason":"end_turn","content":[
          {"type":"thinking","thinking":"","signature":"sig123"},
          {"type":"text","text":"Boost looks normal. "},
          {"type":"text","text":"1.2 bar at idle is fine."}]}
        """.utf8)
        let reply = try ClaudeReply.parse(data)
        XCTAssertEqual(reply.text, "Boost looks normal. 1.2 bar at idle is fine.")

        var c = ClaudeConversation()
        c.appendUser("q")
        c.appendAssistant(reply)
        let msgs = try XCTUnwrap(try json(c.requestBody(system: "s"))["messages"] as? [[String: Any]])
        let content = try XCTUnwrap(msgs[1]["content"] as? [[String: Any]])
        XCTAssertEqual(content[0]["signature"] as? String, "sig123", "thinking blocks go back unchanged")
        XCTAssertEqual(content.count, 3)
    }

    func testFallbackBoundaryEcho() throws {
        let data = Data("""
        {"stop_reason":"end_turn","content":[
          {"type":"thinking","thinking":"","signature":"a"},
          {"type":"text","text":"partial"},
          {"type":"fallback","from":{"model":"claude-opus-5-5"},"to":{"model":"claude-opus-5"}},
          {"type":"thinking","thinking":"","signature":"b"},
          {"type":"text","text":"Answer"}]}
        """.utf8)
        let reply = try ClaudeReply.parse(data)
        XCTAssertEqual(reply.text, "Answer")
        let echoed = ClaudeConversation.echoable(reply.content)
        XCTAssertEqual(echoed.map { $0["type"]?.stringValue }, ["text", "fallback", "thinking", "text"])
    }

    func testRefusalAndErrors() {
        let refusal = Data(#"{"stop_reason":"refusal","stop_details":{"category":"cyber"},"content":[]}"#.utf8)
        XCTAssertThrowsError(try ClaudeReply.parse(refusal)) { XCTAssertEqual($0 as? ClaudeError, .refused(category: "cyber")) }

        let e = ClaudeError.from(status: 401, body: Data(#"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#.utf8))
        XCTAssertEqual(e, .http(status: 401, type: "authentication_error", message: "invalid x-api-key"))
        XCTAssertTrue(e.description.contains("API key was rejected"))
        let credit = ClaudeError.http(status: 400, type: "invalid_request_error", message: "Your credit balance is too low")
        XCTAssertTrue(credit.description.contains("no credit"))

        var c = ClaudeConversation()
        c.appendUser("q")
        c.dropUnansweredUser()
        XCTAssertTrue(c.isEmpty)
    }

    func testSnapshotRendering() {
        var s = MechanicSnapshot(profileName: "Land Cruiser 100 1HD-FTE", connection: "Live data (K-Line)")
        s.vehicle = "Toyota Land Cruiser 100, 1HD-FTE diesel"
        s.ownerNotes = "2003, 280,000 km"
        s.readings = [
            .init(name: "Coolant Temperature", value: "108 °C", min: "80 °C", max: "108 °C",
                  warning: "warns above 105 °C", verified: false, inWarning: true),
        ]
        s.codesRead = true
        s.codes = [.init(code: "P0100", ecu: "13", description: "Mass air flow circuit")]
        let text = s.render()
        XCTAssertTrue(text.contains("Owner's notes: 2003, 280,000 km"))
        XCTAssertTrue(text.contains("Coolant Temperature: 108 °C (min 80 °C, max 108 °C); warns above 105 °C [IN WARNING]"))
        XCTAssertTrue(text.contains("not yet verified"))
        XCTAssertTrue(text.contains("P0100 (stored, ECU 13)"))
        XCTAssertFalse(text.contains("VIN"))
        XCTAssertTrue(s.userMessage(question: "Is it overheating?").hasSuffix("Is it overheating?"))

        let empty = MechanicSnapshot(profileName: "x", connection: "Disconnected").render()
        XCTAssertTrue(empty.contains("Live readings: none"))
        XCTAssertTrue(empty.contains("not read yet"))
    }
}
