import Foundation
import Testing
@testable import Splash

@Suite struct ChatSearchTests {
    private func chat(_ title: String, _ question: String, _ answer: String) -> Conversation {
        Conversation(title: title, messages: [ChatMessage(role: .user, text: question),
                                              ChatMessage(role: .assistant, text: answer)])
    }

    @Test func aLongAnswerIsCutAndKeepsItsQuestion() {
        let long = String(repeating: "word ", count: 800)
        let passages = ChatSearch.passages(of: [chat("a", "Why?", long), chat("b", "No answer yet", "")])
        #expect(passages.count > 2)
        #expect(passages.allSatisfy { $0.text.hasPrefix("Question: Why?\nAnswer: ") && $0.text.count <= ChatSearch.length })
        #expect(passages.map { $0.text.dropFirst("Question: Why?\nAnswer: ".count) }.joined() == long)
    }

    @Test func withoutAModelTheSearchGoesByWords() async {
        let none = URL(filePath: "/none")
        let search = ChatSearch(model: none, index: none)
        let chats = [chat("Money", "What is the budget?", "Two thousand."), chat("Food", "Dinner?", "Soup.")]
        let found = await search.search("budget", in: chats)
        #expect(found.contains("Two thousand.") && !found.contains("Soup."))
        #expect(await search.search("zebra", in: chats) == "Nothing about this was found in past chats.")
    }
}
