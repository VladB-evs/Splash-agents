import Foundation
import IOKit.ps
import Observation

/// Cards on a board, joined by arrows, run from the Start card along the arrows.
struct Workflow: Codable, Identifiable, Equatable, Sendable {
    struct Node: Codable, Identifiable, Equatable, Sendable {
        enum Kind: String, Codable, CaseIterable, Sendable { case start, agent, check, web, note, notify, file }

        var id = UUID()
        var kind: Kind
        /// The card's center on the board.
        var x = 0.0
        var y = 0.0
        /// An agent or check card's agent; nil for Splash.
        var agent: UUID?
        /// In place of the agent's model.
        var model: String?
        /// The extra task, question, address, note, message or file path, as `kind` has it.
        var text = ""
    }

    struct Edge: Codable, Equatable, Hashable, Sendable {
        let from: UUID
        let to: UUID
        /// The answer of a check card that this arrow follows; nil for any other card.
        var branch: Bool?
    }

    struct Schedule: Codable, Equatable, Sendable {
        enum Repeat: String, Codable, CaseIterable, Sendable { case once, daily, weekly }

        var repeats = Repeat.once
        /// Nil runs only when asked.
        var next: Date?

        /// The schedule after a run at `now`: a late run does not repeat the runs it missed.
        func advanced(after now: Date, calendar: Calendar = .current) -> Schedule {
            guard var date = next, date <= now else { return self }
            var new = self
            guard repeats != .once else {
                new.next = nil
                return new
            }
            var steps = 0
            let first = date
            while date <= now {
                steps += repeats == .daily ? 1 : 7
                // From the first date, so that the hour stays across a change of the clocks.
                date = calendar.date(byAdding: .day, value: steps, to: first) ?? now.addingTimeInterval(86_400)
            }
            new.next = date
            return new
        }
    }

    struct Report: Codable, Equatable, Sendable {
        struct Step: Codable, Equatable, Identifiable, Sendable {
            var id: UUID
            var title: String
            var text: String
            var failed = false
        }

        var date = Date.now
        var steps: [Step] = []
        /// Why the run as a whole did not finish.
        var problem: String?

        var failed: Bool { problem != nil || steps.contains(where: \.failed) }
    }

    var id = UUID()
    var name = "New Workflow"
    /// What every agent card is told; chats add to it.
    var context = ""
    var nodes = [Node(kind: .start, x: 0, y: 0)]
    var edges: [Edge] = []
    var schedule = Schedule()
    var report: Report?

    func node(_ id: UUID) -> Node? { nodes.first { $0.id == id } }

    /// Whether an arrow from `from` to `to` makes sense: a run must end, so no arrow may close a circle.
    func canConnect(_ from: UUID, to: UUID) -> Bool {
        guard from != to, let source = node(from), let target = node(to), target.kind != .start, target.kind != .note,
              source.kind != .notify else { return false }
        var seen: Set<UUID> = [], waiting = [to]
        while let next = waiting.popLast() {
            if next == from { return false }
            guard seen.insert(next).inserted else { continue }
            waiting += edges.filter { $0.from == next }.map(\.to)
        }
        return true
    }

    mutating func connect(_ from: UUID, to: UUID, branch: Bool? = nil) {
        guard canConnect(from, to: to) else { return }
        edges.removeAll { $0.from == from && $0.to == to }
        edges.append(Edge(from: from, to: to, branch: branch))
    }

    mutating func remove(node id: UUID) {
        guard node(id)?.kind != .start else { return }
        nodes.removeAll { $0.id == id }
        edges.removeAll { $0.from == id || $0.to == id }
    }
}

/// One run of a workflow's cards.
@MainActor
enum WorkflowRun {
    /// What the cards do outside the board.
    struct Actions {
        var title: (Workflow.Node) -> String
        /// Runs an agent card on its task.
        var agent: (Workflow.Node, String) async throws -> String
        /// Asks an agent card's model a question of yes or no.
        var check: (Workflow.Node, String) async throws -> Bool
        var web: (String) async throws -> String
        var notify: (String) async -> Void
        var file: (String, String) throws -> String
    }

    /// Runs each card once, after every card that points to it. A card runs when an arrow from the Start
    /// card's side reaches it; a note only adds its text. A card that fails stops what follows it alone.
    static func run(_ workflow: Workflow, _ actions: Actions, began: (UUID) -> Void = { _ in }) async throws -> Workflow.Report {
        var report = Workflow.Report()
        /// What each card that ran passes on, and a check card's answer.
        var outputs: [UUID: (text: String, answer: Bool?)] = [:]
        var waiting = workflow.nodes.filter { $0.kind != .note }
        var done: Set<UUID> = Set(workflow.nodes.filter { $0.kind == .note }.map(\.id))
        while let index = waiting.firstIndex(where: { node in workflow.edges.allSatisfy { $0.to != node.id || done.contains($0.from) } }) {
            try Task.checkCancellation()
            let node = waiting.remove(at: index)
            done.insert(node.id)
            if node.kind == .start {
                outputs[node.id] = ("", nil)
                continue
            }
            let incoming = workflow.edges.filter { $0.to == node.id }
            let live = incoming.filter { edge in outputs[edge.from].map { edge.branch == nil || edge.branch == $0.answer } ?? false }
            guard !live.isEmpty else { continue }
            let notes = incoming.compactMap { workflow.node($0.from) }.filter { $0.kind == .note }.map(\.text)
            let input = live.compactMap { edge -> String? in
                guard let source = workflow.node(edge.from), let text = outputs[edge.from]?.text, !text.isEmpty else { return nil }
                return live.count == 1 ? text : "From “\(actions.title(source))”:\n\(text)"
            }.joined(separator: "\n\n")
            began(node.id)
            do {
                var shown: String
                switch node.kind {
                case .agent:
                    let parts = [node.text, section("Notes", notes.joined(separator: "\n")), section("Context", workflow.context),
                                 section("From the steps before", input)]
                    let task = parts.filter { !$0.isEmpty }.joined(separator: "\n\n")
                    shown = try await actions.agent(node, task.isEmpty ? "Do your part of the workflow “\(workflow.name)”." : task)
                    outputs[node.id] = (shown, nil)
                case .check:
                    let parts = [node.text, section("Notes", notes.joined(separator: "\n")), section("Context", workflow.context),
                                 section("What to check", input)]
                    let answer = try await actions.check(node, parts.filter { !$0.isEmpty }.joined(separator: "\n\n"))
                    shown = answer ? "Yes" : "No"
                    // The check passes on what it got.
                    outputs[node.id] = (input, answer)
                case .web:
                    shown = try await actions.web(node.text.trimmingCharacters(in: .whitespacesAndNewlines))
                    outputs[node.id] = (shown, nil)
                case .notify:
                    shown = [node.text, input].filter { !$0.isEmpty }.joined(separator: "\n")
                    if shown.isEmpty { shown = "“\(workflow.name)” reached this step." }
                    await actions.notify(shown)
                case .file:
                    shown = try actions.file(node.text, (notes + [input]).filter { !$0.isEmpty }.joined(separator: "\n\n"))
                    outputs[node.id] = (input, nil)
                case .start, .note:
                    continue
                }
                report.steps.append(.init(id: node.id, title: actions.title(node), text: shown))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                report.steps.append(.init(id: node.id, title: actions.title(node), text: error.localizedDescription, failed: true))
            }
        }
        return report
    }

    private static func section(_ name: String, _ text: String) -> String {
        text.isEmpty ? "" : "\(name):\n\(text)"
    }
}

/// The workflows, their schedule and the one run under way.
@MainActor @Observable
final class WorkflowStore {
    private(set) var workflows: [Workflow] = []
    /// The workflow that runs, and its card.
    private(set) var running: (workflow: UUID, node: UUID?)?
    private(set) var problem: String?
    /// The one the board shows.
    var selection: UUID?
    /// Runs one workflow to its report; set by the app.
    @ObservationIgnored var execute: (@MainActor (Workflow, @escaping @MainActor (UUID) -> Void) async -> Workflow.Report)?
    /// Whether a run can start now.
    @ObservationIgnored var free: @MainActor () -> Bool = { true }
    @ObservationIgnored private var queue: [UUID] = []
    @ObservationIgnored private var run: Task<Void, Never>?
    @ObservationIgnored private var clock: Task<Void, Never>?
    @ObservationIgnored private var awake: NSObjectProtocol?
    @ObservationIgnored private let file: URL
    /// A file that can't be read is never written over.
    @ObservationIgnored private var unreadable = false

    init(file: URL) {
        self.file = file
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            workflows = try JSONDecoder().decode([Workflow].self, from: Data(contentsOf: file))
        } catch {
            unreadable = true
            problem = "Splash can’t read \(file.path). Your changes are not saved."
        }
    }

    func workflow(_ id: UUID?) -> Workflow? { workflows.first { $0.id == id } }

    func named(_ name: String) -> Workflow? {
        workflows.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    func save(_ workflow: Workflow) {
        if let index = workflows.firstIndex(where: { $0.id == workflow.id }) {
            guard workflows[index] != workflow else { return }
            workflows[index] = workflow
        } else {
            workflows.append(workflow)
        }
        write()
    }

    /// Changes one workflow as it is now.
    func change(_ id: UUID, _ change: (inout Workflow) -> Void) {
        guard var workflow = workflow(id) else { return }
        change(&workflow)
        save(workflow)
    }

    func remove(_ id: UUID) {
        if running?.workflow == id { stop() }
        queue.removeAll { $0 == id }
        workflows.removeAll { $0.id == id }
        write()
    }

    // MARK: Runs

    /// Looks for due runs from now on.
    func startClock() {
        clock?.cancel()
        clock = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    /// Queues what is due, and starts the next run.
    func tick(now: Date = .now) {
        for workflow in workflows where workflow.schedule.next.map({ $0 <= now }) == true {
            change(workflow.id) { $0.schedule = $0.schedule.advanced(after: now) }
            if !queue.contains(workflow.id) { queue.append(workflow.id) }
        }
        startNext()
        stayAwake(now: now)
    }

    func runNow(_ id: UUID) {
        if !queue.contains(id) && running?.workflow != id { queue.append(id) }
        startNext()
        stayAwake()
    }

    /// Whether the workflow waits for its turn.
    func queued(_ id: UUID) -> Bool { queue.contains(id) }

    func stop() {
        run?.cancel()
    }

    func quit() {
        clock?.cancel()
        queue = []
        run?.cancel()
    }

    private func startNext() {
        guard running == nil, let execute, !queue.isEmpty, free() else { return }
        let id = queue.removeFirst()
        guard let workflow = workflow(id) else { return startNext() }
        running = (id, nil)
        // What stays if the app ends before the run does.
        change(id) { $0.report = .init(problem: "The run was interrupted.") }
        run = Task { [weak self] in
            let report = await execute(workflow) { node in self?.running = (id, node) }
            guard let self else { return }
            change(id) { $0.report = report }
            running = nil
            startNext()
            stayAwake()
        }
    }

    /// Keeps an idle Mac awake during a run, and on power while one comes within a day. A closed lid still sleeps.
    private func stayAwake(now: Date = .now) {
        let soon = workflows.contains { $0.schedule.next.map { $0.timeIntervalSince(now) < 86_400 } == true }
        let needed = running != nil || (soon && IOPSGetTimeRemainingEstimate() == kIOPSTimeRemainingUnlimited)
        if needed, awake == nil {
            awake = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "A workflow waits or runs")
        } else if !needed, let activity = awake {
            ProcessInfo.processInfo.endActivity(activity)
            awake = nil
        }
    }

    private func write() {
        guard !unreadable else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(workflows).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            problem = nil
        } catch {
            problem = "Splash can’t save the workflows: \(error.localizedDescription)"
        }
    }
}
