import XCTest
@testable import RelativityCore

final class ACPCodecAndModelsTests: XCTestCase {
    func testRpcIdDecodesIntAndString() throws {
        let strData = #"{"jsonrpc":"2.0","id":"jetski-acp-front:3","method":"session/request_permission","params":{"sessionId":"s1"}}"#.data(using: .utf8)!
        let decodedReq = try ACPCodec.decodeIncoming(strData)
        guard case .request(let req) = decodedReq else {
            return XCTFail("Expected request")
        }
        XCTAssertEqual(req.id, .string("jetski-acp-front:3"))
        XCTAssertEqual(req.method, "session/request_permission")

        let intData = #"{"jsonrpc":"2.0","id":42,"result":{"stopReason":"end_turn"}}"#.data(using: .utf8)!
        let decodedResp = try ACPCodec.decodeIncoming(intData)
        guard case .response(let resp) = decodedResp else {
            return XCTFail("Expected response")
        }
        XCTAssertEqual(resp.id, .int(42))
    }

    func testPairingPayloadParsing() {
        let uri = "relativity://pair?v=2&id=host-123&name=MacBook%20Pro&url=wss%3A%2F%2Fmac.ts.net%2Fws%2Fv2&token=abc123"
        let parsed = PairingPayload.parse(uri)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.version, 2)
        XCTAssertEqual(parsed?.hostId, "host-123")
        XCTAssertEqual(parsed?.name, "MacBook Pro")
        XCTAssertEqual(parsed?.endpointURL, "wss://mac.ts.net/ws/v2")
        XCTAssertEqual(parsed?.token, "abc123")

        XCTAssertNil(PairingPayload.parse("https://example.com"))
        XCTAssertNil(PairingPayload.parse("relativity://pair?v=2&id=only-id"))
    }

    func testSessionUpdateEnvelopeAndIdempotentTimelineReducer() throws {
        let json1 = #"{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Hello "}},"_meta":{"relativitySeq":1,"ts":"2026-12-06T00:00:00Z"}}"#
        let json2 = #"{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"world"}},"_meta":{"relativitySeq":2,"ts":"2026-12-06T00:00:01Z"}}"#
        let jsonTool = #"{"sessionId":"s1","update":{"sessionUpdate":"tool_call","toolCallId":"tc1","name":"run_command","status":"pending","title":"ls"},"_meta":{"relativitySeq":3,"ts":"2026-12-06T00:00:02Z"}}"#
        let jsonToolDone = #"{"sessionId":"s1","update":{"sessionUpdate":"tool_call_update","toolCallId":"tc1","status":"completed","rawOutput":{"exit_code":0}},"_meta":{"relativitySeq":4,"ts":"2026-12-06T00:00:03Z"}}"#

        let dec = JSONDecoder()
        let e1 = SessionUpdateEnvelope.parse(from: try dec.decode(JSONValue.self, from: json1.data(using: .utf8)!))!
        let e2 = SessionUpdateEnvelope.parse(from: try dec.decode(JSONValue.self, from: json2.data(using: .utf8)!))!
        let e3 = SessionUpdateEnvelope.parse(from: try dec.decode(JSONValue.self, from: jsonTool.data(using: .utf8)!))!
        let e4 = SessionUpdateEnvelope.parse(from: try dec.decode(JSONValue.self, from: jsonToolDone.data(using: .utf8)!))!

        var items: [TimelineItem] = []
        var seq: UInt64 = 0
        seq = TimelineReducer.apply(e1, to: &items, lastAppliedSeq: seq)
        seq = TimelineReducer.apply(e2, to: &items, lastAppliedSeq: seq)
        // Re-apply duplicate e2 -> must be ignored idempotently
        seq = TimelineReducer.apply(e2, to: &items, lastAppliedSeq: seq)
        seq = TimelineReducer.apply(e3, to: &items, lastAppliedSeq: seq)
        seq = TimelineReducer.apply(e4, to: &items, lastAppliedSeq: seq)

        XCTAssertEqual(seq, 4)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].role, .assistant)
        XCTAssertEqual(items[0].text, "Hello world")
        XCTAssertEqual(items[1].role, .tool)
        XCTAssertEqual(items[1].toolCall?.status, "completed")
        XCTAssertEqual(items[1].toolCall?.rawOutput?["exit_code"]?.int64Value, 0)
    }

    func testComposerConfigClassificationIsMutuallyExclusive() {
        let modelOnly = ConfigOption(
            id: "model",
            name: "Model",
            category: "model",
            currentValue: "gemini-4-neon",
            options: [ConfigOptionChoice(value: "gemini-4-neon", name: "Gemini 4 Neon")]
        )
        let classifiedModelOnly = ComposerConfigClassification.classify([modelOnly])
        XCTAssertEqual(classifiedModelOnly.model?.id, "model")
        XCTAssertNil(classifiedModelOnly.thought)
        XCTAssertNil(classifiedModelOnly.mode)

        let thoughtOpt = ConfigOption(
            id: "thought_level",
            name: "Thinking Level",
            category: nil,
            currentValue: "high",
            options: [ConfigOptionChoice(value: "high", name: "High")]
        )
        let modeOpt = ConfigOption(
            id: "permission_mode",
            name: "Permission Mode",
            category: nil,
            currentValue: "auto",
            options: [ConfigOptionChoice(value: "auto", name: "Auto")]
        )
        let classifiedAll = ComposerConfigClassification.classify([modelOnly, thoughtOpt, modeOpt])
        XCTAssertEqual(classifiedAll.model?.id, "model")
        XCTAssertEqual(classifiedAll.thought?.id, "thought_level")
        XCTAssertEqual(classifiedAll.mode?.id, "permission_mode")
    }
}
