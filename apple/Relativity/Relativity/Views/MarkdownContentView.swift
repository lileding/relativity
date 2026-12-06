import RelativityCore
import SwiftUI

struct MarkdownContentView: View {
    let text: String

    var body: some View {
        TranscriptMarkdown(text: text) { code in
            PlatformClipboard.copy(code)
        }
    }
}
