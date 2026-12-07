import RelativityCore
import SwiftUI

struct MarkdownContentView: View, Equatable {
    let text: String

    static func == (lhs: MarkdownContentView, rhs: MarkdownContentView) -> Bool {
        lhs.text == rhs.text
    }

    var body: some View {
        TranscriptMarkdown(text: text) { code in
            PlatformClipboard.copy(code)
        }
        .equatable()
    }
}
