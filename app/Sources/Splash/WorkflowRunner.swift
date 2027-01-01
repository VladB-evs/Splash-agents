import Foundation
import UserNotifications

/// The Mac's notifications, which only an app bundle can post.
final class Notifications: NSObject, UNUserNotificationCenterDelegate, Sendable {
    static let shared = Notifications()

    private var center: UNUserNotificationCenter? {
        Bundle.main.bundleURL.pathExtension == "app" ? .current() : nil
    }

    /// Asks the user once, as macOS does.
    func allow() {
        center?.delegate = self
        center?.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func post(_ title: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = String(body.prefix(240))
        content.sound = .default
        center?.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    /// Shows them while Splash is in front, too.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions { [.banner, .sound] }
}

struct WorkflowFailure: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

extension AppState {
    /// A card's name on the board and in reports.
    func title(of node: Workflow.Node) -> String {
        switch node.kind {
        case .start: "Start"
        case .agent: hub.agent(node.agent).name
        case .check: "Check"
        case .web: "Web"
        case .note: "Note"
        case .notify: "Notification"
        case .file: "Save to File"
        }
    }

    /// Runs the workflow with a model that loads for it, then puts the model as it was, and tells the user.
    func perform(_ workflow: Workflow, began: @escaping @MainActor (UUID) -> Void) async -> Workflow.Report {
        let before = checkedModel
        let picked = selection
        let started = Date.now
        var notified = false
        let actions = WorkflowRun.Actions(
            title: { self.title(of: $0) },
            agent: { node, task in
                let target = try await self.workflowTarget(node)
                await self.hub.ready()
                return try await self.hub.perform(self.hub.agent(node.agent), task: task, target: target,
                                                  files: self.chats.attachments, unattended: true)
            },
            check: { node, question in
                var target = try await self.workflowTarget(node)
                target.instructions = "Answer the question with one word only: yes or no."
                target.tools = []
                if self.server.reasoning?.thinks != nil { target.effort = "none" }
                var answer = ""
                for try await delta in try await ChatClient.reply(to: [ChatMessage(role: .user, text: question)], with: target,
                                                                  files: self.chats.attachments) {
                    answer += delta.text
                }
                let word = answer.lowercased().split { !$0.isLetter }.first
                guard word == "yes" || word == "no" else { throw WorkflowFailure("The model did not answer yes or no: \(answer.prefix(200))") }
                return word == "yes"
            },
            web: { address in
                guard !address.isEmpty else { throw WorkflowFailure("This card has no address and no search words.") }
                return address.lowercased().hasPrefix("http") ? try await Web.read(address) : try await Web.search(address)
            },
            notify: { text in
                notified = true
                Notifications.shared.post(workflow.name, text)
            },
            file: { path, text in try Self.append(text, to: path, for: workflow.name) })

        var report: Workflow.Report
        do {
            report = try await WorkflowRun.run(workflow, actions, began: began)
            if report.steps.isEmpty { report.problem = "No card ran. Connect a card to the Start card." }
        } catch is CancellationError {
            report = .init(problem: "You stopped the run.")
        } catch {
            report = .init(problem: error.localizedDescription)
        }

        // The model goes back as it was, unless the user took it over meanwhile.
        let used = chats.conversations.contains { $0.updated > started }
        if !used, chats.streaming == nil, voice == nil, checkedModel != before {
            if let before { choose(before) } else { stop() }
            // A start picks its model; the user's pick stays.
            selection = picked
        }

        if report.failed {
            let why = report.problem ?? report.steps.first(where: \.failed).map { "\($0.title): \($0.text)" } ?? ""
            Notifications.shared.post("\(workflow.name) did not finish", why)
        } else if !notified {
            Notifications.shared.post("\(workflow.name) is done", report.steps.last?.text ?? "")
        }
        return report
    }

    /// Loads the card's model if it does not run.
    private func workflowTarget(_ node: Workflow.Node) async throws -> ChatTarget {
        let installed = node.model.flatMap { id in self.installed.contains { $0.id == id } ? id : nil }
        guard let model = installed ?? model(for: node.agent) else { throw WorkflowFailure("No model is installed.") }
        guard await load(model), let target = target(for: node.agent) else {
            throw WorkflowFailure("The model \(displayName(of: model)) did not start.")
        }
        return target
    }

    /// Adds `text` under the date at the end of the file; with no path, one in Documents.
    nonisolated static func append(_ text: String, to path: String, for workflow: String) throws -> String {
        let path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = workflow.replacing("/", with: "-")
        let file = URL(filePath: path.isEmpty ? "~/Documents/Splash Workflows/\(name).md" : path,
                       directoryHint: .notDirectory).path(percentEncoded: false)
        let url = URL(filePath: (file as NSString).expandingTildeInPath)
        guard url.path.hasPrefix("/"), !url.lastPathComponent.hasPrefix(".") else {
            throw WorkflowFailure("Give a full path to a file that is not hidden.")
        }
        // A wrong path must not change a script or a settings file.
        guard ["md", "txt", "csv", "log"].contains(url.pathExtension.lowercased()) else {
            throw WorkflowFailure("The file name must end in .md, .txt, .csv or .log.")
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) { try Data().write(to: url) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("## \(Date.now.formatted(date: .abbreviated, time: .shortened))\n\n\(text)\n\n".utf8))
        return "Saved to \(url.path)"
    }
}
