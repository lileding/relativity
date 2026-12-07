import RelativityCore
import SwiftUI

struct MarkdownContentView: View, Equatable {
    let text: String
    var fontScale: CGFloat = 1.0

    static func == (lhs: MarkdownContentView, rhs: MarkdownContentView) -> Bool {
        lhs.text == rhs.text
            && Int((lhs.fontScale * 100).rounded()) == Int((rhs.fontScale * 100).rounded())
    }

    var body: some View {
        TranscriptMarkdown(text: text, fontScale: fontScale) { code in
            PlatformClipboard.copy(code)
        }
        .equatable()
    }
}
