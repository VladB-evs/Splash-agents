import Foundation
import Testing

@testable import Splash

/// A fake of `Fakes`, run until the test ends, and the port it listens on.
private final class Fake {
    let process = Process()
    let port: Int

    init(_ script: String, _ arguments: [String]) throws {
        process.executableURL = URL(filePath: "/usr/bin/python3")
        process.arguments = [try #require(Bundle.module.path(forResource: script, ofType: "py", inDirectory: "Fakes"))] + arguments
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        port = try #require(Int(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    deinit { process.terminate() }
}

private func stdioServer() throws -> MCPServer {
    let script = try #require(Bundle.module.path(forResource: "mcp_server", ofType: "py", inDirectory: "Fakes"))
    return MCPServer(name: "calc", transport: .stdio, command: "/usr/bin/python3 '\(script)'")
}

@MainActor
struct AgentHubTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "splash-agents-\(UUID().uuidString)")

    private func target(_ port: Int, _ hub: AgentHub) -> ChatTarget {
        let splash = hub.agent(nil)
        return ChatTarget(url: URL(string: "http://127.0.0.1:\(port)")!, model: "a/b", acceptsImages: false, effort: "",
                          instructions: splash.instructions, tools: hub.tools(for: splash))
    }

    private func store(_ hub: AgentHub) -> ChatStore {
        let store = ChatStore(folder: folder.appending(path: "chats"))
        store.toolbox = ChatStore.Toolbox(
            title: { hub.title(of: $0, for: hub.agent($1)) },
            independent: { hub.independent($0, for: hub.agent($1)) },
            run: { [files = store.attachments] in
                await hub.run($0, for: hub.agent($1), target: $2, files: files, progress: $3)
            })
        return store
    }

    private func requests() throws -> [[String: Any]] {
        try String(contentsOf: folder.appending(path: "requests.jsonl"), encoding: .utf8).split(separator: "\n").map {
            try #require(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
    }

    /// The server reuses a prompt only up to its first change, and the tools come first in it.
    @Test func theSameRequestIsWrittenTheSame() throws {
        let hub = AgentHub(file: folder.appending(path: "agents.json"))
        let target = target(1, hub)
        #expect(target.tools.count > 2)
        let messages = [ChatMessage(role: .user, text: "Hi")]
        let bodies = try (0..<50).map { _ in
            try ChatClient.body(messages, effort: "", vision: false, files: folder, instructions: target.instructions, tools: target.tools)
        }
        #expect(Set(bodies).count == 1)
        let counts = try (0..<50).map { _ in try ChatClient.countRequest(messages, with: target, files: folder).httpBody }
        #expect(Set(counts).count == 1)
    }

    @Test func callsThatOnlyReadRunAtOnceAndOthersInTheirTurn() async {
        let calls = ["read1", "read2", "write1", "write2", "read3"].map { ToolCall(id: $0, name: $0) }
        var events: [String] = [], results: [Int: String] = [:]
        await ToolRound.run(calls, independent: { $0.name.hasPrefix("read") }) { _, call in
            events.append("+\(call.name)")
            try? await Task.sleep(for: .milliseconds(call.name == "read1" ? 150 : 30))
            events.append("-\(call.name)")
            return (call.name, false)
        } done: { results[$0] = $1.text }
        #expect(events == ["+read1", "+read2", "-read2", "-read1", "+write1", "-write1", "+write2", "-write2", "+read3", "-read3"])
        #expect((0..<5).map { results[$0] } == calls.map(\.name))
    }

    @Test func questionsWaitForEachOther() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let hub = AgentHub(file: folder.appending(path: "agents.json"))
        hub.save(try stdioServer())
        await hub.ready()
        let splash = hub.agent(nil)
        let target = ChatTarget(url: URL(string: "http://127.0.0.1:1")!, model: "a/b", acceptsImages: false, effort: "")
        func add(_ a: Int) -> Task<(text: String, failed: Bool), Never> {
            Task { await hub.run(ToolCall(id: "\(a)", name: "calc__add", arguments: "{\"a\":\(a),\"b\":1}"), for: splash,
                                 target: target, files: folder) }
        }
        let first = add(1)
        try await waitFor(hub.approval != nil, "the first question")
        let shown = hub.approval?.id
        let second = add(2), third = add(3)
        try await Task.sleep(for: .milliseconds(100))
        #expect(hub.approval?.id == shown)
        // One that is stopped takes only its own question away.
        second.cancel()
        #expect(await second.value.failed)
        #expect(hub.approval?.id == shown)
        hub.decide(.always)
        #expect(await first.value.text == "sum=2")
        #expect(await third.value.text == "sum=4")
        #expect(hub.approval == nil)
        hub.quit()
    }

    @Test func aStdioServerListsAndRunsItsTools() async throws {
        let connection = try MCPConnection(try stdioServer(), environment: ProcessInfo.processInfo.environment)
        let tools = try await connection.start()
        #expect(tools.map(\.name) == ["add"])
        let result = try await connection.call("add", arguments: #"{"a":2,"b":3}"#)
        #expect(result.text == "sum=5" && !result.failed)
        await connection.close()
    }

    @Test func aHttpServerGetsItsHeadersAndSession() async throws {
        let fake = try Fake("mcp_server", ["http"])
        let server = MCPServer(name: "calc", url: "http://127.0.0.1:\(fake.port)/mcp", headers: "Authorization: Bearer secret")
        let connection = try MCPConnection(server, environment: [:])
        #expect(try await connection.start().map(\.name) == ["add"])
        #expect(try await connection.call("add", arguments: #"{"a":4,"b":3}"#).text == "sum=7")
        await connection.close()
    }

    @Test func aCommandThatStopsSaysWhy() async throws {
        let server = MCPServer(name: "broken", transport: .stdio, command: "echo no such module >&2; exit 1")
        let connection = try MCPConnection(server, environment: ProcessInfo.processInfo.environment)
        await #expect(throws: MCPError.self) { try await connection.start() }
        await connection.close()
    }

    @Test func splashDelegatesToAnAgentThatUsesAToolOnceAllowed() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fake = try Fake("agent_server", [folder.path])
        let file = folder.appending(path: "agents.json")
        let hub = AgentHub(file: file)
        hub.save(try stdioServer())
        await hub.ready()
        var adder = AgentProfile()
        adder.name = "Adder"
        adder.instructions = "You add."
        hub.save(adder)
        // Splash keeps none of the server's tools, so that it delegates.
        var splash = AgentProfile.splash
        splash.servers = []
        hub.save(splash)
        #expect(hub.tools(for: splash).map(\.name) == [AgentHub.recall, AgentHub.remember, AgentHub.webSearch, AgentHub.readWebPage, AgentHub.delegate, AgentHub.create, AgentHub.edit])

        let store = store(hub)
        store.send("Add 2 and 3", attachments: [], to: target(fake.port, hub))
        try await waitFor(hub.approval != nil, "the question")
        #expect(hub.approval?.agent == "Adder" && hub.approval?.tool == "add")
        let during = store.reply?.message.steps?.first?.runs.first?.title
        hub.decide(.always)
        try await waitFor(store.streaming == nil, "the reply")

        let answer = try #require(store.current?.messages.last)
        #expect(answer.text == "Result: Result: sum=5" && answer.error == nil)
        #expect(answer.steps?.first?.runs.first?.title == "Asked Adder")
        // While the sub-agent worked, the chat said on what.
        #expect(during == "Asked Adder · calc · add")
        let sent = try requests()
        #expect(sent.count == 4)
        let inner = try #require(sent[1]["messages"] as? [[String: Any]])
        #expect(inner.first?["content"] as? String == "You add.\n\n" + hub.memory.prompt)

        // The next message sends the call and its result back, and an allowed tool is not asked for again.
        let kept = Seen { store.current?.messages.last?.error }
        store.send("Again", attachments: [], to: target(fake.port, hub))
        try await waitFor(store.streaming == nil, "the second reply")
        // Between the tool and the answer, the chat was kept as if it ended there.
        #expect(kept.values.contains("The reply was interrupted."))
        #expect(hub.approval == nil && store.current?.messages.last?.error == nil)
        let history = try #require(try requests()[4]["messages"] as? [[String: Any]])
        #expect(history.map { $0["role"] as? String } == ["system", "user", "assistant", "tool", "assistant", "user"])

        // What was kept is read again, the file for its owner alone.
        store.flush()
        #expect(ChatStore(folder: folder.appending(path: "chats")).conversations.first?.messages.count == 4)
        #expect(AgentHub(file: file).agents.map(\.name) == ["Splash", "Adder"])
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
        hub.quit()
    }

    @Test func splashCreatesAnAgentOnlyWhenAllowed() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let hub = AgentHub(file: folder.appending(path: "agents.json"))
        let splash = hub.agent(nil)
        #expect(hub.tools(for: splash).map(\.name) == [AgentHub.recall, AgentHub.remember, AgentHub.webSearch, AgentHub.readWebPage, AgentHub.create])
        #expect(hub.instructions(for: splash) == splash.instructions + "\n\n" + AgentHub.guide + "\n\n" + hub.memory.prompt)

        let call = ToolCall(id: "1", name: AgentHub.create,
                            arguments: #"{"name":"Chef","purpose":"Food","instructions":"You cook."}"#)
        let target = ChatTarget(url: URL(string: "http://127.0.0.1:1")!, model: "a/b", acceptsImages: false, effort: "")
        for (answer, names) in [(AgentHub.Approval.Answer.deny, ["Splash"]), (.once, ["Splash", "Chef"])] {
            let running = Task { await hub.run(call, for: splash, target: target, files: folder) }
            try await waitFor(hub.approval != nil, "the question")
            #expect(hub.approval?.newAgent == "Chef")
            hub.decide(answer)
            #expect(await running.value.failed == (answer == .deny))
            #expect(hub.agents.map(\.name) == names)
        }
        let chef = hub.subagents[0]
        #expect(chef.purpose == "Food" && hub.instructions(for: chef) == "You cook.\n\n" + hub.memory.prompt)
        #expect(hub.tools(for: chef).map(\.name) == [AgentHub.recall, AgentHub.remember, AgentHub.webSearch, AgentHub.readWebPage])
        // The name is taken, and a sub-agent can't create agents: neither asks.
        #expect(await hub.run(call, for: splash, target: target, files: folder).failed)
        #expect(await hub.run(call, for: chef, target: target, files: folder).failed)
        #expect(hub.approval == nil && hub.agents.count == 2)
    }

    @Test func splashEditsAnAgentInPlace() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let hub = AgentHub(file: folder.appending(path: "agents.json"))
        var chef = AgentProfile()
        chef.name = "Chef"
        chef.purpose = "Food"
        chef.instructions = "You cook."
        hub.save(chef)
        let splash = hub.agent(nil)
        let target = ChatTarget(url: URL(string: "http://127.0.0.1:1")!, model: "a/b", acceptsImages: false, effort: "")

        let read = await hub.run(ToolCall(id: "1", name: AgentHub.edit, arguments: #"{"agent":"chef"}"#),
                                 for: splash, target: target, files: folder)
        #expect(!read.failed && read.text.contains("You cook.") && hub.approval == nil)

        let call = ToolCall(id: "2", name: AgentHub.edit, arguments: #"{"agent":"Chef","instructions":"You bake."}"#)
        for (answer, instructions) in [(AgentHub.Approval.Answer.deny, "You cook."), (.once, "You bake.")] {
            let running = Task { await hub.run(call, for: splash, target: target, files: folder) }
            try await waitFor(hub.approval != nil, "the question")
            #expect(hub.approval?.editedAgent == "Chef")
            hub.decide(answer)
            #expect(await running.value.failed == (answer == .deny))
            #expect(hub.subagents.map(\.instructions) == [instructions])
        }
        #expect(hub.subagents[0].id == chef.id && hub.subagents[0].purpose == "Food")
    }

    @Test func aDeniedToolDoesNotRunAndStopEndsTheQuestion() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fake = try Fake("agent_server", [folder.path])
        let hub = AgentHub(file: folder.appending(path: "agents.json"))
        hub.save(try stdioServer())
        await hub.ready()
        let store = store(hub)
        store.send("Add", attachments: [], to: target(fake.port, hub))
        try await waitFor(hub.approval != nil, "the question")
        hub.decide(.deny)
        try await waitFor(store.streaming == nil, "the reply")
        #expect(store.current?.messages.last?.text == "Result: The user did not allow this tool.")

        store.send("Add again", attachments: [], to: target(fake.port, hub))
        try await waitFor(hub.approval != nil, "the question")
        store.stop()
        try await waitFor(store.streaming == nil, "the stop")
        #expect(hub.approval == nil && store.current?.messages.last?.stopped == true)
        hub.quit()
    }
}
