import SwiftUI

/// The settings of the selected agent, in the chat's place.
struct AgentPanel: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let agent = state.hub.agent(state.chats.agent)
        AgentForm(agent: agent)
            .id(agent.id)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// The MCP servers that give agents tools, on a page of their own: a card for each, which opens its settings.
struct ServersPage: View {
    @Environment(AppState.self) private var state
    /// The server whose settings show; nil for the cards.
    @State private var picked: UUID?

    var body: some View {
        Group {
            if let server = state.hub.servers.first(where: { $0.id == picked }) {
                detail(server)
            } else {
                cards
            }
        }
        .frame(maxWidth: 600, maxHeight: .infinity, alignment: .top)
        .frame(maxWidth: .infinity)
    }

    private var cards: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("MCP Servers").font(.title2.weight(.semibold))
                    Text("Connect servers to give your agents tools. A tool asks you before it runs.")
                        .foregroundStyle(.secondary)
                }
                .padding(.bottom, 6)
                ForEach(state.hub.servers) { server in
                    Button { picked = server.id } label: {
                        ServerCard(server: server, status: state.hub.statuses[server.id])
                    }
                    .buttonStyle(.plain)
                }
                Button(action: add) { Label("Add Server", systemImage: "plus") }
                    .controlSize(.large)
                if let problem = state.hub.problem { Text(problem).foregroundStyle(.red) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
    }

    private func detail(_ server: MCPServer) -> some View {
        VStack(spacing: 0) {
            Button { picked = nil } label: { Label("MCP Servers", systemImage: "chevron.left") }
                .buttonStyle(.hover)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.top, 14)
            ServerForm(server: server).id(server.id)
        }
    }

    private func add() {
        let hub = state.hub
        var added = MCPServer()
        var number = 1
        repeat {
            added.name = number == 1 ? "server" : "server \(number)"
            number += 1
        } while hub.servers.contains { $0.name == added.name }
        added.enabled = false
        hub.save(added)
        picked = added.id
    }
}

/// One server in the list: its name, and how its connection does.
private struct ServerCard: View {
    let server: MCPServer
    let status: AgentHub.Status?
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        HStack(spacing: 10) {
            light.frame(width: 12, height: 12)
            VStack(alignment: .leading, spacing: 2) {
                Text(server.name.isEmpty ? "Unnamed" : server.name).font(.headline)
                Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary)
        }
        .padding(14)
        .background(.primary.opacity(hovering ? 0.07 : 0.04), in: shape)
        .overlay(shape.strokeBorder(.separator.opacity(0.7), lineWidth: 1))
        .contentShape(shape)
        .onHover { hovering = $0 }
    }

    private var summary: String {
        switch status {
        case nil, .off?: "Not connected"
        case .connecting?: "Connecting…"
        case .failed(let why)?: why
        case .connected(let tools)?: "Connected · \(tools.count) \(tools.count == 1 ? "tool" : "tools")"
        }
    }

    @ViewBuilder private var light: some View {
        switch status {
        case nil, .off?: Light(color: .secondary.opacity(0.5))
        case .connecting?: ProgressView().controlSize(.mini)
        case .failed?: Light(color: .red)
        case .connected?: Light()
        }
    }
}

private struct AgentForm: View {
    @Environment(AppState.self) private var state
    @State var agent: AgentProfile
    @State private var removing = false
    @State private var customizing = false

    var body: some View {
        let hub = state.hub
        let saved = hub.agent(agent.id)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(spacing: 6) {
                    AgentFace(agent: saved, size: 72)
                        .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
                        .padding(.bottom, 4)
                    Text(saved.name).font(.title3.weight(.semibold))
                    Tag(text: saved.shownTag)
                }
                .frame(maxWidth: .infinity)
                if !agent.isSplash {
                    field("Name") { TextField("Name", text: $agent.name) }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Button { withAnimation(Motion.settle) { customizing.toggle() } } label: {
                        HStack(spacing: 5) {
                            Text("Customization")
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .rotationEffect(.degrees(customizing ? 90 : 0))
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(customizing ? "Expanded" : "Collapsed")
                    if customizing {
                        field(nil) { LookPicker(name: agent.name, look: $agent.face, current: agent.look) }
                    }
                }
                field("Tag") {
                    TextField("Tag", text: Binding(get: { agent.tag ?? "" }, set: { agent.tag = $0 }),
                              prompt: Text(agent.isSplash ? "General" : "A few words").foregroundStyle(.tertiary))
                }
                if !agent.isSplash {
                    field("When to use it") {
                        TextField("When to use it", text: $agent.purpose,
                                  prompt: Text("Splash reads this to choose this agent").foregroundStyle(.tertiary), axis: .vertical)
                            .lineLimit(2...4)
                    }
                }
                if state.installed.count > 1 || agent.model != nil {
                    field("Default model") {
                        Picker("Default model", selection: $agent.model) {
                            Text("Automatic").tag(String?.none)
                            ForEach(state.installed) { model in
                                Text(state.displayName(of: model.id)).tag(String?.some(model.id))
                            }
                            // A default whose files are gone stays listed.
                            if let own = agent.model, !state.installed.contains(where: { $0.id == own }) {
                                Text("\(state.displayName(of: own)) (not on this Mac)").tag(String?.some(own))
                            }
                        }
                    }
                }
                field("Instructions") {
                    TextEditor(text: $agent.instructions)
                        .font(.body)
                        .scrollContentBackground(.hidden)
                        // The editor insets its text by 5 points.
                        .padding(.horizontal, -5)
                        .frame(height: 160)
                        .overlay(alignment: .topLeading) {
                            if agent.instructions.isEmpty {
                                Text("How this agent must work")
                                    .foregroundStyle(.tertiary)
                                    .padding(.leading, 5)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                        .accessibilityLabel("Instructions")
                }
                field("Tools") { tools(hub) }
                if let problem = hub.problem { Text(problem).foregroundStyle(.red) }
                if !agent.isSplash {
                    Button("Delete Agent…", role: .destructive) { removing = true }
                        .buttonStyle(.hover)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity)
                }
            }
            .textFieldStyle(.plain)
            .labelsHidden()
            .padding(20)
            .frame(maxWidth: 600)
            .frame(maxWidth: .infinity)
        }
        .confirmationDialog("Delete “\(agent.name)”?", isPresented: $removing) {
            Button("Delete", role: .destructive) {
                hub.remove(agent: agent.id)
                state.newChat(with: AgentProfile.splashID)
            }
        } message: {
            Text("Its chats move to Splash.")
        }
        // Splash can change the agent while this form shows it.
        .onChange(of: saved) { _, saved in agent = saved }
        .onChange(of: agent) { _, agent in
            var agent = agent
            // Splash names its agents in a tool call: each name is one, and its own.
            let others = hub.agents.filter { $0.id != agent.id }.map { $0.name.lowercased() }
            if !agent.isSplash && (agent.name.isEmpty || others.contains(agent.name.lowercased())) {
                agent.name = hub.agent(agent.id).name
            }
            // A new default ends the model picked in the composer.
            if agent.model != hub.agent(agent.id).model { state.pickedModels[agent.id] = nil }
            hub.save(agent)
        }
    }

    /// A caption over a bordered box.
    private func field(_ title: String?, @ViewBuilder content: () -> some View) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return VStack(alignment: .leading, spacing: 6) {
            if let title { Text(title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary) }
            content()
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.primary.opacity(0.04), in: shape)
                .overlay(shape.strokeBorder(.separator.opacity(0.7), lineWidth: 1))
        }
    }

    @ViewBuilder private func tools(_ hub: AgentHub) -> some View {
        if hub.servers.isEmpty {
            Button("Add an MCP Server…") { state.section = .mcp }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
        } else {
            VStack(spacing: 8) {
                toggle("All MCP servers", isOn: Binding(get: { agent.servers == nil },
                                                       set: { agent.servers = $0 ? nil : Set(hub.servers.map(\.id)) }))
                if agent.servers != nil {
                    ForEach(hub.servers) { server in
                        toggle(server.name, isOn: Binding(
                            get: { agent.servers?.contains(server.id) == true },
                            set: { if $0 { agent.servers?.insert(server.id) } else { agent.servers?.remove(server.id) } }))
                    }
                }
            }
        }
    }

    private func toggle(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack {
            Text(title).lineLimit(1)
            Spacer(minLength: 8)
            Toggle(title, isOn: isOn).toggleStyle(.switch).controlSize(.mini)
        }
    }
}

/// Edits a copy, which Save and Connect keeps and connects to.
private struct ServerForm: View {
    @Environment(AppState.self) private var state
    @State private var server: MCPServer

    init(server: MCPServer) {
        var server = server
        // A server just added is turned on by its first save.
        if server.url.isEmpty && server.command.isEmpty { server.enabled = true }
        _server = State(initialValue: server)
    }

    var body: some View {
        let hub = state.hub
        Form {
            TextField("Name", text: $server.name)
            Picker("Type", selection: $server.transport) {
                Text("URL").tag(MCPServer.Transport.http)
                Text("Command").tag(MCPServer.Transport.stdio)
            }
            .pickerStyle(.segmented)
            if server.transport == .http {
                TextField("URL", text: $server.url, prompt: Text("http://localhost:3000/mcp"))
                TextField("Headers", text: $server.headers, prompt: Text("Authorization: Bearer …"), axis: .vertical)
                    .lineLimit(1...4)
            } else {
                TextField("Command", text: $server.command, prompt: Text("npx -y my-mcp-server"))
                TextField("Environment", text: $server.environment, prompt: Text("API_TOKEN=…"), axis: .vertical)
                    .lineLimit(1...4)
            }
            Toggle("Enabled", isOn: $server.enabled)
            HStack {
                Spacer()
                Button("Save and Connect") { hub.save(server) }
            }
            status(hub.statuses[server.id])
            Button("Remove Server", role: .destructive) { hub.remove(server: server.id) }
                .foregroundStyle(.red)
            if hub.allowedTools > 0 {
                Button("Ask Again for All \(hub.allowedTools) Allowed Tools") { hub.forgetAllowed() }
            }
            if let problem = hub.problem { Text(problem).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder private func status(_ status: AgentHub.Status?) -> some View {
        Section("Status") {
            switch status {
            case nil, .off?:
                Text("Not connected").foregroundStyle(.secondary)
            case .connecting?:
                HStack { ProgressView().controlSize(.small); Text("Connecting…") }
            case .failed(let why)?:
                Label(why, systemImage: "exclamationmark.triangle.fill").textSelection(.enabled)
            case .connected(let tools)?:
                Label("Connected · \(tools.count) \(tools.count == 1 ? "tool" : "tools")", systemImage: "checkmark.circle.fill")
                ForEach(tools, id: \.name) { tool in
                    VStack(alignment: .leading) {
                        Text(tool.name)
                        Text(tool.description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }
        }
    }
}
