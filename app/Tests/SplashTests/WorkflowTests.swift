import Foundation
import Testing

@testable import Splash

@MainActor
struct WorkflowTests {
    typealias Node = Workflow.Node

    private let start = Node(kind: .start), note = Node(kind: .note, text: "Note"), web = Node(kind: .web, text: "rain")
    private let check = Node(kind: .check, text: "Rain?"), yes = Node(kind: .agent, text: "Yes path")
    private let no = Node(kind: .agent, text: "No path"), notify = Node(kind: .notify)

    private func board() -> Workflow {
        var workflow = Workflow(name: "W", context: "Home", nodes: [start, note, web, check, yes, no, notify])
        workflow.connect(start.id, to: web.id)
        workflow.connect(web.id, to: check.id)
        workflow.connect(check.id, to: yes.id, branch: true)
        workflow.connect(check.id, to: no.id, branch: false)
        workflow.connect(note.id, to: yes.id)
        workflow.connect(yes.id, to: notify.id)
        workflow.connect(no.id, to: notify.id)
        return workflow
    }

    private func actions(answer: Bool = true, fails: Bool = false, tasks: @escaping (String) -> Void = { _ in }) -> WorkflowRun.Actions {
        .init(title: { $0.kind.rawValue },
              agent: { _, task in
                  tasks(task)
                  return "done"
              },
              check: { _, _ in answer },
              web: { _ in if fails { throw WorkflowFailure("Offline") } else { "Forecast" } },
              notify: { _ in }, file: { _, _ in "" })
    }

    @Test func anArrowNeverClosesACircle() {
        let workflow = board()
        #expect(!workflow.canConnect(notify.id, to: web.id))
        #expect(!workflow.canConnect(yes.id, to: web.id))
        #expect(!workflow.canConnect(yes.id, to: start.id))
        #expect(workflow.canConnect(web.id, to: notify.id))
    }

    @Test func aCheckTakesOneWay() async throws {
        var tasks: [String] = []
        let report = try await WorkflowRun.run(board(), actions(answer: true) { tasks.append($0) })
        #expect(tasks == ["Yes path\n\nNotes:\nNote\n\nContext:\nHome\n\nFrom the steps before:\nForecast"])
        #expect(report.steps.map(\.id) == [web.id, check.id, yes.id, notify.id])
        let other = try await WorkflowRun.run(board(), actions(answer: false))
        #expect(other.steps.map(\.id) == [web.id, check.id, no.id, notify.id])
    }

    @Test func aFailureStopsWhatFollowsItOnly() async throws {
        var workflow = board()
        let side = Node(kind: .agent, text: "Side")
        workflow.nodes.append(side)
        workflow.connect(start.id, to: side.id)
        let report = try await WorkflowRun.run(workflow, actions(fails: true))
        #expect(report.failed)
        #expect(report.steps.map(\.id) == [web.id, side.id])
    }

    @Test func aLateRunIsNotRepeatedForEachMissedDay() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Bucharest")!
        let first = calendar.date(from: DateComponents(year: 2026, month: 3, day: 27, hour: 9))!
        let now = calendar.date(from: DateComponents(year: 2026, month: 3, day: 30, hour: 12))!
        let next = Workflow.Schedule(repeats: .daily, next: first).advanced(after: now, calendar: calendar).next
        #expect(next == calendar.date(from: DateComponents(year: 2026, month: 3, day: 31, hour: 9)))
        #expect(Workflow.Schedule(repeats: .once, next: first).advanced(after: now).next == nil)
        #expect(AgentHub.time("11:00", now: now, calendar: calendar)
                == calendar.date(from: DateComponents(year: 2026, month: 3, day: 31, hour: 11)))
        #expect(AgentHub.time("2026-03-01 11:00", now: now, calendar: calendar) == nil)
    }

    @Test func aDueWorkflowRunsOnceAndIsKept() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "workflows-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = WorkflowStore(file: file)
        var runs = 0
        store.execute = { _, _ in
            runs += 1
            return .init()
        }
        var workflow = board()
        workflow.schedule.next = .now.addingTimeInterval(-60)
        store.save(workflow)
        store.tick()
        store.tick()
        while store.running != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(runs == 1)
        #expect(WorkflowStore(file: file).workflows.first?.schedule.next == nil)
        #expect(WorkflowStore(file: file).workflows.first?.report?.failed == false)
    }

    @Test func aRunWithoutTheUserChangesNothing() async {
        let folder = FileManager.default.temporaryDirectory.appending(path: "workflows-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let hub = AgentHub(file: folder.appending(path: "agents.json"))
        hub.workflows = WorkflowStore(file: folder.appending(path: "workflows.json"))
        let target = ChatTarget(url: URL(string: "http://127.0.0.1:1")!, model: "a/b", acceptsImages: false, effort: "")
        for name in AgentHub.attended {
            let result = await hub.run(ToolCall(id: "1", name: name), for: hub.agent(nil), target: target, files: folder,
                                       unattended: true)
            #expect(result.failed)
        }
        #expect(hub.approval == nil)
    }

    @Test func aChatSchedulesAWorkflowOnceTheUserAllowsIt() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "workflows-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let hub = AgentHub(file: folder.appending(path: "agents.json"))
        let store = WorkflowStore(file: folder.appending(path: "workflows.json"))
        hub.workflows = store
        let target = ChatTarget(url: URL(string: "http://127.0.0.1:1")!, model: "a/b", acceptsImages: false, effort: "")
        let call = ToolCall(id: "1", name: AgentHub.scheduleWorkflow,
                            arguments: #"{"name":"News","task":"Read the news","context":"Only tech","in_minutes":60}"#)
        let result = Task { await hub.run(call, for: hub.agent(nil), target: target, files: folder) }
        while hub.approval == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(store.workflows.isEmpty)
        hub.decide(.once)
        #expect(await !result.value.failed)
        let workflow = try #require(store.named("News"))
        #expect(workflow.context == "Only tech")
        #expect(workflow.nodes.map(\.kind) == [.start, .agent, .notify])
        #expect(workflow.edges.count == 2)
        #expect(workflow.schedule.next != nil)
    }

    @Test func aFileCardWritesOnlyTextFiles() {
        #expect(throws: (any Error).self) { try AppState.append("x", to: "~/.zshrc", for: "W") }
        #expect(throws: (any Error).self) { try AppState.append("x", to: "/tmp/run.sh", for: "W") }
    }
}
