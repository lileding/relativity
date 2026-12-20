import XCTest
@testable import RelativityCore

final class RenderingTests: XCTestCase {
    func testDiffParserTracksMultipleFilesAndLineNumbers() {
        let diff = """
        diff --git a/src/main.rs b/src/main.rs
        index 111..222 100644
        --- a/src/main.rs
        +++ b/src/main.rs
        @@ -10,3 +10,4 @@ fn main() {
         let a = 1;
        -let b = 2;
        +let b = 3;
        +let c = 4;
         println!("{}", a);
        """
        let files = DiffParser.parse(diff)
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files[0].displayPath, "src/main.rs")
        XCTAssertEqual(files[0].additionsCount, 2)
        XCTAssertEqual(files[0].deletionsCount, 1)

        let lines = files[0].hunks[0].lines
        XCTAssertEqual(lines[0].oldLineNumber, 10)
        XCTAssertEqual(lines[0].newLineNumber, 10)
        XCTAssertEqual(lines[1].kind, .deletion)
        XCTAssertEqual(lines[1].oldLineNumber, 11)
        XCTAssertNil(lines[1].newLineNumber)
        XCTAssertEqual(lines[2].kind, .addition)
        XCTAssertNil(lines[2].oldLineNumber)
        XCTAssertEqual(lines[2].newLineNumber, 11)
    }

    func testConversationTimelineProjectsActivityRunsAndPreservesOrder() {
        var items: [TimelineItem] = [
            TimelineItem(id: "u1", role: .user, text: "Summarize this project", firstSeq: 1, lastSeq: 1),
            TimelineItem(id: "th1", role: .thought, text: "Checking repository files", firstSeq: 2, lastSeq: 2, timestamp: "2026-12-06T15:00:00Z")
        ]
        for idx in 1...30 {
            let seq = UInt64(2 + idx)
            let status = idx == 29 ? "failed" : (idx == 30 ? "in_progress" : "completed")
            items.append(
                TimelineItem(
                    id: "tc-\(idx)",
                    role: .tool,
                    text: "",
                    toolCall: TimelineToolCall(
                        toolCallId: "tc-\(idx)",
                        name: "read_file",
                        kind: "read",
                        title: "File src/file_\(idx).c",
                        status: status
                    ),
                    firstSeq: seq,
                    lastSeq: seq
                )
            )
        }
        items.append(TimelineItem(id: "a1", role: .assistant, text: "Initial overview.", firstSeq: 33, lastSeq: 33))
        items.append(
            TimelineItem(
                id: "tc-31",
                role: .tool,
                text: "",
                toolCall: TimelineToolCall(
                    toolCallId: "tc-31",
                    name: "run_command",
                    kind: "execute",
                    title: "git status",
                    status: "completed"
                ),
                firstSeq: 34,
                lastSeq: 34
            )
        )
        items.append(TimelineItem(id: "a2", role: .assistant, text: "Final summary.", firstSeq: 35, lastSeq: 35))

        let entries = ConversationTimeline.project(items)
        XCTAssertEqual(entries.count, 5)

        guard case .message(let m0) = entries[0],
              case .activityRun(let run1) = entries[1],
              case .message(let m2) = entries[2],
              case .activityRun(let run2) = entries[3],
              case .message(let m4) = entries[4] else {
            return XCTFail("Unexpected projected structure")
        }

        XCTAssertEqual(m0.id, "u1")
        XCTAssertEqual(run1.id, "run:2")
        XCTAssertEqual(run1.stepCount, 31)
        XCTAssertEqual(run1.thoughtCount, 1)
        XCTAssertEqual(run1.completedToolCount, 28)
        XCTAssertEqual(run1.failedToolCount, 1)
        XCTAssertEqual(run1.activeToolCount, 1)
        XCTAssertEqual(run1.latestActiveItem?.id, "tc-30")
        XCTAssertNotNil(run1.startedAt)
        XCTAssertEqual(m2.id, "a1")
        XCTAssertEqual(run2.id, "run:34")
        XCTAssertEqual(run2.stepCount, 1)
        XCTAssertEqual(m4.id, "a2")

        // Simulate late update completing an earlier tool in run1; run IDs and step count stay stable.
        if let idx = items.firstIndex(where: { $0.id == "tc-30" }) {
            items[idx].toolCall?.status = "completed"
            items[idx].lastSeq = 36
        }
        let updated = ConversationTimeline.project(items)
        guard case .activityRun(let run1Updated) = updated[1] else {
            return XCTFail("Expected updated run1")
        }
        XCTAssertEqual(run1Updated.id, run1.id)
        XCTAssertEqual(run1Updated.stepCount, 31)
        XCTAssertEqual(run1Updated.activeToolCount, 0)
        XCTAssertEqual(run1Updated.completedToolCount, 29)
    }

    func testReadableStepTitlePreservesRelativePath() {
        let readItem = TimelineItem(
            id: "r1",
            role: .tool,
            text: "",
            toolCall: TimelineToolCall(
                toolCallId: "r1",
                name: "read_file",
                kind: "read",
                title: "File ../../dfly-gpu/DragonFlyBSD/README.md",
                status: "completed"
            )
        )
        let (title, detail) = ConversationTimeline.readableStepTitle(for: readItem)
        XCTAssertEqual(title, "Read README.md")
        XCTAssertEqual(detail, "../../dfly-gpu/DragonFlyBSD/README.md")
    }

    func testCodexQuestionsAndHistoricalReply() throws {
        let message = #"""
            {"id":"q","role":"assistant","text":"Which?\n- A\n- B","itemId":"call_a","turnId":"origin",
             "questions":[{"title":"Which?","options":["A","B"]},{"title":"Why?"}]}
            """#
        let item = try JSONDecoder().decode(TimelineItem.self, from: Data(message.utf8))
        guard case .questionPrompt(let prompt) = ConversationTimeline.project([item]).first else {
            return XCTFail("Expected a selectable Codex question")
        }
        XCTAssertFalse(prompt.isResolved)
        XCTAssertEqual(prompt.questions.map(\.question), ["Which?", "Why?"])
        XCTAssertEqual(prompt.questions[0].options.map(\.rawText), ["A", "B"])
        XCTAssertTrue(prompt.questions[1].options.isEmpty)
        let reply = TimelineItem(
            id: "r", role: .user,
            text: #"""
                <send_user_message_question_reply>
                [{"questionItemId":"[\"request_user_input_async\",\"call_a\",0]","question":"Which?","answer":"B"},
                 {"questionItemId":"[\"request_user_input_async\",\"call_a\",1]","question":"Why?","answer":"补充说明"}]
                </send_user_message_question_reply>
                """#)
        let step = TimelineItem(role: .tool, text: "Read")
        let entries = ConversationTimeline.project([item, step, reply])
        guard case .questionPrompt(let answered) = entries.first, case .message(let result) = entries.last else {
            return XCTFail("Expected resolved prompt and clean reply")
        }
        XCTAssertTrue(answered.isResolved)
        XCTAssertEqual(result.text, "Which?\nB\n\nWhy?\n补充说明")
        XCTAssertEqual(result.id, reply.id)
        XCTAssertEqual(ConversationTimeline.project([reply]).first, .message(result))
        var old = TimelineItem(id: "old", role: .assistant, text: item.text)
        old.itemId = "call_a"
        XCTAssertEqual(ConversationTimeline.project([old]), [.message(old)])
        guard case .questionPrompt(let restored) = ConversationTimeline.project([old, step, reply]).first else {
            return XCTFail("Legacy prompt must match by call ID across tool steps")
        }
        XCTAssertTrue(restored.isResolved)
        var malformed = reply
        malformed.text += " examples"
        XCTAssertEqual(ConversationTimeline.project([malformed]), [.message(malformed)])
    }

    func testCodexSubmitUsesIndexedReplyAndCustomText() throws {
        let prompt = AskQuestionPrompt(
            toolCallId: "call_1", status: "pending",
            questions: [
                AskQuestionItem(
                    index: 0, question: "Which?", options: [AskQuestionOption(index: 0, rawText: "A")],
                    isMultiSelect: false),
                AskQuestionItem(index: 1, question: "Why?", options: [], isMultiSelect: false),
            ], isResolved: false, isCodex: true)
        let answer = try AskQuestionAnswerFormatter.codexReply(
            prompt: prompt, answers: [0: .init(selectedIndices: [0], skipped: false)],
            custom: [1: "中文 \"test\"\nsecond line"])
        XCTAssertTrue(answer.hasPrefix("<send_user_message_question_reply>\n"))
        let data = Data(try XCTUnwrap(answer.split(separator: "\n").dropFirst().first).utf8)
        let rows = try JSONDecoder().decode([[String: String]].self, from: data)
        XCTAssertEqual(rows[0]["answer"], "A")
        XCTAssertEqual(rows[1]["answer"], "中文 \"test\"\nsecond line")
        XCTAssertEqual(rows[1]["questionItemId"], #"["request_user_input_async","call_1",1]"#)
        let reply = TimelineItem(role: .user, text: answer)
        guard case .message(let clean) = ConversationTimeline.project([reply]).first else {
            return XCTFail("Expected a readable answer")
        }
        XCTAssertEqual(clean.text, "Which?\nA\n\nWhy?\n中文 \"test\"\nsecond line")
    }

    func testConversationTimelineExtractsAskQuestionAndSuppressesFallbackDump() {
        let rawQuestions: JSONValue = .array([
            .object([
                "question": .string("How should syscaps update across migration?"),
                "is_multi_select": .bool(false),
                "options": .array([
                    .string("(Recommended) Recompute from target ns"),
                    .string("Keep monotonic intersection")
                ])
            ]),
            .object([
                "question": .string("Which regression suites should run?"),
                "is_multi_select": .bool(true),
                "options": .array([
                    .string("Single-threaded migration"),
                    .string("Multi-threaded LWP sync"),
                    .string("Non-root delegation")
                ])
            ])
        ])

        let askItem = TimelineItem(
            id: "ask-1",
            role: .tool,
            text: "",
            toolCall: TimelineToolCall(
                toolCallId: "call_ask_1",
                name: "ask_question",
                kind: "other",
                title: "Run ask_question",
                status: "pending",
                rawInput: .object(["questions": rawQuestions])
            ),
            firstSeq: 10,
            lastSeq: 11
        )
        let fallbackDump = TimelineItem(
            id: "fallback-1",
            role: .assistant,
            text: """

            How should syscaps update across migration?
            - [1] (Recommended) Recompute from target ns
            - [2] Keep monotonic intersection

            Which regression suites should run?
            - [1] Single-threaded migration
            - [2] Multi-threaded LWP sync
            - [3] Non-root delegation
            """,
            firstSeq: 12,
            lastSeq: 12
        )

        var items: [TimelineItem] = [
            TimelineItem(id: "u1", role: .user, text: "Check jailns", firstSeq: 1, lastSeq: 1),
            TimelineItem(id: "a1", role: .assistant, text: "Please confirm these 2 details:", firstSeq: 2, lastSeq: 2),
            askItem,
            fallbackDump
        ]

        let pendingEntries = ConversationTimeline.project(items)
        XCTAssertEqual(pendingEntries.count, 3)
        guard case .message(let m0) = pendingEntries[0],
              case .message(let m1) = pendingEntries[1],
              case .questionPrompt(let prompt) = pendingEntries[2] else {
            return XCTFail("Expected user, assistant prose, and interactive questionPrompt (without duplicate fallback)")
        }
        XCTAssertEqual(m0.id, "u1")
        XCTAssertEqual(m1.id, "a1")
        XCTAssertFalse(prompt.isResolved)
        XCTAssertEqual(prompt.questions.count, 2)
        XCTAssertFalse(prompt.questions[0].isMultiSelect)
        XCTAssertTrue(prompt.questions[0].options[0].isRecommended)
        XCTAssertEqual(prompt.questions[0].options[0].displayText, "Recompute from target ns")
        XCTAssertTrue(prompt.questions[1].isMultiSelect)
        XCTAssertEqual(prompt.questions[1].options.count, 3)

        items.append(TimelineItem(id: "u2", role: .user, text: "Answered", firstSeq: 13, lastSeq: 13))
        let resolvedEntries = ConversationTimeline.project(items)
        guard case .questionPrompt(let resolvedPrompt) = resolvedEntries[2] else {
            return XCTFail("Expected questionPrompt at index 2")
        }
        XCTAssertTrue(resolvedPrompt.isResolved)
    }

    func testAskQuestionAnswerFormatterFormatsSingleMultiAndSkipped() {
        let singlePrompt = AskQuestionPrompt(
            toolCallId: "q-single",
            status: "pending",
            questions: [
                AskQuestionItem(
                    index: 0,
                    question: "Pick one option",
                    options: [
                        AskQuestionOption(index: 0, rawText: "(Recommended) Alpha"),
                        AskQuestionOption(index: 1, rawText: "Beta")
                    ],
                    isMultiSelect: false
                )
            ],
            isResolved: false
        )
        XCTAssertEqual(
            AskQuestionAnswerFormatter.format(
                prompt: singlePrompt,
                answers: [0: AskQuestionAnswerFormatter.Answer(selectedIndices: [0], skipped: false)]
            ),
            "[1] (Recommended) Alpha"
        )
        XCTAssertEqual(
            AskQuestionAnswerFormatter.format(
                prompt: singlePrompt,
                answers: [0: AskQuestionAnswerFormatter.Answer(selectedIndices: [], skipped: true)]
            ),
            "Skipped"
        )

        let multiPrompt = AskQuestionPrompt(
            toolCallId: "q-multi",
            status: "pending",
            questions: [
                AskQuestionItem(
                    index: 0,
                    question: "First?",
                    options: [
                        AskQuestionOption(index: 0, rawText: "One"),
                        AskQuestionOption(index: 1, rawText: "Two")
                    ],
                    isMultiSelect: false
                ),
                AskQuestionItem(
                    index: 1,
                    question: "Second?",
                    options: [
                        AskQuestionOption(index: 0, rawText: "A"),
                        AskQuestionOption(index: 1, rawText: "B"),
                        AskQuestionOption(index: 2, rawText: "C")
                    ],
                    isMultiSelect: true
                ),
                AskQuestionItem(
                    index: 2,
                    question: "Third?",
                    options: [
                        AskQuestionOption(index: 0, rawText: "Yes"),
                        AskQuestionOption(index: 1, rawText: "No")
                    ],
                    isMultiSelect: false
                )
            ],
            isResolved: false
        )

        let formatted = AskQuestionAnswerFormatter.format(
            prompt: multiPrompt,
            answers: [
                0: AskQuestionAnswerFormatter.Answer(selectedIndices: [1], skipped: false),
                1: AskQuestionAnswerFormatter.Answer(selectedIndices: [2, 0], skipped: false),
                2: AskQuestionAnswerFormatter.Answer(selectedIndices: [], skipped: true)
            ]
        )
        XCTAssertEqual(
            formatted,
            """
            1. First?
               Answer: [2] Two

            2. Second?
               Answer: [1] A; [3] C

            3. Third?
               Answer: Skipped
            """
        )
    }
}
