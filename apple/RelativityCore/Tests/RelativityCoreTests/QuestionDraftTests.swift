import XCTest

@testable import RelativityCore

final class QuestionDraftTests: XCTestCase {
    private func request() throws -> TimelineItem {
        let json = #"""
            {"id":"a","role":"assistant","text":"Which?","itemId":"call_a","questions":[
                {"title":"Which?","options":["iPhone","iPad","Mac"]},
                {"title":"All?","options":["A","B","C"],"isMultiSelect":true},
                {"title":"Any?","options":["A","B"],"is_multi_select":true}
            ]}
            """#
        return try JSONDecoder().decode(TimelineItem.self, from: Data(json.utf8))
    }

    func testSingleChoiceAndCustomAreExclusiveButRestoreDraft() throws {
        let draft = try XCTUnwrap(QuestionDraft.pending(in: [request()], retaining: []).first)
        XCTAssertFalse(draft.current.isMultiSelect)
        XCTAssertFalse(draft.canAdvance)
        draft.text = "  \n"
        XCTAssertFalse(draft.canAdvance)
        draft.text = "Other"
        draft.toggle(1)
        draft.toggle(2)
        // SwiftUI can write the displayed empty string back as the field resigns focus.
        draft.text = ""
        XCTAssertEqual(draft.selected, [2])
        XCTAssertEqual(draft.text, "")
        draft.beginEditing()
        XCTAssertEqual(draft.text, "Other")
        XCTAssertTrue(draft.selected.isEmpty)
        draft.text = ""
        XCTAssertFalse(draft.canAdvance)
    }

    func testPendingPromptPresentsOnceAndKeepsItsPageUntilAnswered() throws {
        let item = try request()
        let draft = try XCTUnwrap(QuestionDraft.pending(in: [item], retaining: []).first)
        XCTAssertTrue(draft.isPresented)
        draft.toggle(1)
        draft.next()
        XCTAssertTrue(draft.current.isMultiSelect)
        draft.toggle(2)
        draft.toggle(1)
        draft.toggle(1)
        draft.text = "  Extra  "
        draft.toggle(0)
        draft.isPresented = false
        let live = [item, TimelineItem(role: .tool, text: "Read")]
        let resumed = try XCTUnwrap(QuestionDraft.pending(in: live, retaining: [draft]).first)
        XCTAssertTrue(resumed === draft)
        XCTAssertFalse(resumed.isPresented)
        XCTAssertEqual(resumed.page, 1)
        XCTAssertEqual(resumed.selected, [0, 2])
        resumed.previous()
        XCTAssertEqual(resumed.selected, [1])
        resumed.next()
        resumed.next()
        XCTAssertTrue(resumed.current.isMultiSelect)
        resumed.text = "Ignore"
        resumed.skip()
        let reply = TimelineItem(role: .user, text: try resumed.reply())
        XCTAssertTrue(QuestionDraft.pending(in: live + [reply], retaining: [draft]).isEmpty)
        guard case .message(let answer) = ConversationTimeline.project([reply]).first else {
            return XCTFail("Expected a readable Codex reply")
        }
        XCTAssertEqual(answer.text, "Which?\niPad\n\nAll?\nA\nC\nExtra\n\nAny?\nSkipped")
        XCTAssertTrue(
            QuestionDraft.pending(in: [item, TimelineItem(role: .user, text: "Later")], retaining: []).isEmpty)
    }

    func testReplyOnlyRemovesMatchingCall() throws {
        let first = try request()
        var other = try request()
        other.itemId = "call_b"
        let pending = QuestionDraft.pending(in: [first, other], retaining: [])
        XCTAssertEqual(pending.count, 2)
        let draft = try XCTUnwrap(pending.last)
        draft.isPresented = false
        let reply = TimelineItem(role: .user, text: try XCTUnwrap(pending.first).reply())
        let after = QuestionDraft.pending(in: [first, other, reply], retaining: pending)
        XCTAssertEqual(after.count, 1)
        XCTAssertTrue(after.first === draft)
        XCTAssertFalse(draft.isPresented)
    }

    func testAgyPreservesOptionIndicesAndFreeText() throws {
        let tool = TimelineToolCall(
            toolCallId: "a", name: "ask_question", status: "pending",
            rawInput: .object([
                "questions": .array([
                    .null,
                    .object([
                        "question": .string("Pick"), "options": .array([.string("A"), .string(""), .string("C")]),
                        "is_multi_select": .bool(true),
                    ]),
                ])
            ]))
        let item = TimelineItem(role: .tool, text: "", toolCall: tool)
        let draft = try XCTUnwrap(QuestionDraft.pending(in: [item], retaining: []).first)
        draft.text = " Pencil "
        XCTAssertEqual(try draft.reply(), "Pencil")
        draft.toggle(2)
        draft.toggle(0)
        XCTAssertEqual(try draft.reply(), "[1] A\n[3] C\nPencil")
        draft.skip()
        XCTAssertEqual(try draft.reply(), "Skipped")
    }
}
