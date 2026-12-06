import XCTest
import SwiftUI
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

    func testTranscriptMarkdownAndStepTitleHelpers() {
        let md = """
        ## Architecture

        | Layer | Key Files | Responsibilities |
        | :--- | :--- | :--- |
        | Device Lifecycle | `nvgpu_device.c`, `nvgpu_chip.c`, `nvgpu_unload.c`, `nvgpu_intr.c` | Manages GPU PCI device lifecycle, BAR mapping, firmware loading, and interrupt dispatch. |
        | GSP-RM Backend | `nvgsp_boot.c`, `nvgsp_rpc.c`, `nvgsp_vram.c` | Boots RISC-V GSP firmware and handles RPC message queues. |

        ```c
        int nvgpu_attach(device_t dev) {
            return 0;
        }
        ```
        """
        let view = TranscriptMarkdown(text: md) { _ in }
        XCTAssertEqual(view.text, md)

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
}
