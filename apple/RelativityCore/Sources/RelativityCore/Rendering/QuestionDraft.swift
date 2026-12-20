import Foundation
import Observation

@Observable
public final class QuestionDraft: Identifiable {
    public let prompt: AskQuestionPrompt
    public var isPresented = true
    public var submitted = false
    public private(set) var page = 0
    private var selections: [Int: Set<Int>] = [:]
    private var notes: [Int: String] = [:]

    private init(_ prompt: AskQuestionPrompt) {
        self.prompt = prompt
    }

    // Reconcile only live history. Loading older transcript pages must never open a sheet.
    static func pending(in items: [TimelineItem], retaining drafts: [QuestionDraft]) -> [QuestionDraft] {
        ConversationTimeline.pendingQuestions(in: items).map { prompt in
            drafts.first {
                $0.prompt.id == prompt.id && $0.prompt.questions == prompt.questions
            } ?? QuestionDraft(prompt)
        }
    }

    public var current: AskQuestionItem { prompt.questions[page] }
    public var isLast: Bool { page + 1 == prompt.questions.count }
    public var selected: Set<Int> { selections[current.index] ?? [] }

    public var text: String {
        get {
            guard current.isMultiSelect || selected.isEmpty else { return "" }
            return notes[current.index] ?? ""
        }
        set {
            // A resigning field may echo its blank placeholder after an option was selected.
            guard current.isMultiSelect || selected.isEmpty else { return }
            notes[current.index] = newValue
        }
    }

    public var canAdvance: Bool {
        !selected.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func beginEditing() {
        if !current.isMultiSelect { selections[current.index] = nil }
    }

    public func toggle(_ option: Int) {
        if current.isMultiSelect {
            selections[current.index, default: []].formSymmetricDifference([option])
        } else {
            selections[current.index] = [option]
        }
    }

    public func skip() {
        selections[current.index] = nil
        notes[current.index] = nil
    }

    public func previous() {
        if page > 0 { page -= 1 }
    }

    public func next() {
        if !isLast { page += 1 }
    }

    public func reply() throws -> String {
        var answers: [Int: AskQuestionAnswerFormatter.Answer] = [:]
        var custom: [Int: String] = [:]
        for question in prompt.questions {
            let index = question.index
            let choices = selections[index] ?? []
            if question.isMultiSelect || choices.isEmpty {
                custom[index] = notes[index]?.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            answers[index] = .init(
                selectedIndices: Array(choices), skipped: choices.isEmpty && (custom[index] ?? "").isEmpty)
        }
        if prompt.isCodex {
            return try AskQuestionAnswerFormatter.codexReply(prompt: prompt, answers: answers, custom: custom)
        }
        return AskQuestionAnswerFormatter.format(prompt: prompt, answers: answers, custom: custom)
    }
}
