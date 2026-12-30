import SwiftUI

/// The sidebar: Splash at the top, the other agents under it, each agent's chats in its drop-down, and Settings.
struct AgentSidebar<Actions: View>: View {
    @Environment(AppState.self) private var state
    /// Minimized: the tabs' icons and the agents only.
    var narrow = false
    @Binding var deletion: ChatDeletion?
    @ViewBuilder let actions: (Conversation) -> Actions
    /// The agents whose chats show.
    @State private var open: Set<UUID> = []
    /// The agent whose chats show beside the rail.
    @State private var flyout: UUID?

    var body: some View {
        if narrow { rail } else { full }
    }

    /// The agents show on every tab.
    private var rail: some View {
        let current = state.hub.agent(state.chats.agent).id
        let selected = state.section == .chat ? current : nil
        return VStack(spacing: 0) {
            SidebarTabs(narrow: true)
            Hairline(.horizontal).padding(.vertical, 8)
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(state.hub.agents) { agent in
                        // A click on the selected agent shows its chats.
                        Button {
                            if selected == agent.id { flyout = agent.id } else { select(agent) }
                        } label: {
                            VStack(spacing: 4) {
                                AgentFace(agent: agent, size: 40)
                                Text(agent.name).font(.caption2.weight(.medium)).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .padding(.horizontal, 3)
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .agentCard(selected: selected == agent.id)
                        .contextMenu { menu(agent) }
                        .help(agent.name)
                        .popover(isPresented: Binding(get: { flyout == agent.id }, set: { if !$0 { flyout = nil } }),
                                 arrowEdge: .trailing) {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(agent.name).font(.headline).padding(.horizontal, 8)
                                    chatList(of: agent)
                                }
                                .padding(10)
                            }
                            .frame(width: 260, height: 360)
                        }
                        .accessibilityAddTraits(selected == agent.id ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 6)
            }
            Hairline(.horizontal)
            VStack(spacing: 6) {
                Button { state.addAgent() } label: {
                    Image(systemName: "plus").foregroundStyle(.secondary).frame(width: 36, height: 30).contentShape(.rect)
                }
                .buttonStyle(HoverStyle(padding: EdgeInsets()))
                .help("New Agent")
                .accessibilityLabel("New Agent")
                SettingsButton(narrow: true)
            }
            .padding(.vertical, 10)
        }
    }

    @ViewBuilder private var full: some View {
        let hub = state.hub
        let current = hub.agent(state.chats.agent).id
        // Only the Chat has a selected agent.
        let selected = state.section == .chat ? current : nil
        VStack(spacing: 0) {
            SidebarTabs()
            switch state.section {
            case .meetings:
                MeetingList()
            case .workflows:
                Spacer(minLength: 0)
            default:
                ScrollView {
                    LazyVStack(spacing: 2) {
                        splash(hub.agents[0], selected: selected == AgentProfile.splashID)
                        if !hub.subagents.isEmpty {
                            Text("Agents")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .textCase(.uppercase)
                                .kerning(0.6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(EdgeInsets(top: 16, leading: 8, bottom: 4, trailing: 8))
                                .accessibilityAddTraits(.isHeader)
                        }
                        ForEach(hub.subagents) { agent in
                            row(agent, selected: selected == agent.id)
                        }
                    }
                    .padding(10)
                }
            }
            Hairline(.horizontal)
            VStack(spacing: 2) {
                if state.section != .meetings && state.section != .workflows {
                    Button { state.addAgent() } label: {
                        FooterLabel(symbol: "plus", title: "New Agent")
                    }
                    .buttonStyle(HoverStyle(padding: EdgeInsets()))
                }
                SettingsButton()
            }
            .padding(10)
        }
        // The agent of the chat that opens shows its chats.
        .onChange(of: current, initial: true) { _, id in open.insert(id) }
    }

    private func splash(_ agent: AgentProfile, selected: Bool) -> some View {
        VStack(spacing: 2) {
            Button { select(agent) } label: {
                HStack(spacing: 12) {
                    AgentFace(agent: agent, size: 48)
                        .shadow(color: .black.opacity(0.14), radius: 5, y: 2)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(agent.name).font(.headline).lineLimit(1)
                        Tag(text: agent.shownTag)
                    }
                    Spacer(minLength: 0)
                }
                .padding(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 32))
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .agentCard(selected: selected)
            .overlay(alignment: .trailing) { disclosure(agent).padding(.trailing, 6) }
            .contextMenu { menu(agent) }
            .accessibilityAddTraits(selected ? .isSelected : [])
            if open.contains(agent.id) { chats(of: agent) }
        }
    }

    private func row(_ agent: AgentProfile, selected: Bool) -> some View {
        VStack(spacing: 2) {
            Button { select(agent) } label: {
                HStack(spacing: 10) {
                    AgentFace(agent: agent, size: 38)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(agent.name).font(.body.weight(.medium)).lineLimit(1)
                        Tag(text: agent.shownTag)
                    }
                    Spacer(minLength: 0)
                }
                .padding(EdgeInsets(top: 7, leading: 8, bottom: 7, trailing: 32))
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .agentCard(selected: selected)
            .overlay(alignment: .trailing) { disclosure(agent).padding(.trailing, 6) }
            .contextMenu { menu(agent) }
            .accessibilityAddTraits(selected ? .isSelected : [])
            if open.contains(agent.id) { chats(of: agent) }
        }
    }

    private func disclosure(_ agent: AgentProfile) -> some View {
        let shown = open.contains(agent.id)
        return Button {
            if open.remove(agent.id) == nil { open.insert(agent.id) }
        } label: {
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(shown ? 90 : 0))
                .frame(width: 22, height: 22)
                .contentShape(.rect)
        }
        .buttonStyle(HoverStyle(padding: EdgeInsets()))
        .help(shown ? "Hide Chats" : "Show Chats")
        .accessibilityLabel(shown ? "Hide \(agent.name)’s Chats" : "Show \(agent.name)’s Chats")
    }

    private func select(_ agent: AgentProfile) {
        state.section = .chat
        state.showsPanel = false
        state.select(agent: agent.id)
        state.draft.focus()
    }

    private func newChat(_ agent: AgentProfile) {
        state.section = .chat
        state.newChat(with: agent.id)
        state.draft.focus()
    }

    @ViewBuilder private func menu(_ agent: AgentProfile) -> some View {
        Button("New Chat") { newChat(agent) }
        Button("Agent Settings…") {
            state.select(agent: agent.id)
            state.showPanel()
        }
    }

    private func chats(of agent: AgentProfile) -> some View {
        chatList(of: agent)
            .padding(.leading, 9)
            // A line from the agent to its chats.
            .overlay(alignment: .leading) { Rectangle().fill(.separator).frame(width: 1) }
            .padding(.leading, 26)
            .padding(.vertical, 3)
    }

    private func chatList(of agent: AgentProfile) -> some View {
        let chats = state.chats
        let inChat = state.section == .chat
        let shown = ChatSection.of(state.conversations(of: agent.id), now: .now).flatMap(\.chats)
        return VStack(spacing: 1) {
            Button {
                flyout = nil
                newChat(agent)
            } label: {
                Label("New Chat", systemImage: "square.and.pencil")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
            }
            .buttonStyle(HoverStyle(padding: EdgeInsets(top: 5, leading: 8, bottom: 5, trailing: 8),
                                    held: inChat && chats.selection == nil && state.hub.agent(chats.newAgent).id == agent.id))
            ForEach(shown) { conversation in
                ChatRow(conversation: conversation, open: inChat && chats.selection == conversation.id,
                        answering: chats.streaming == conversation.id) {
                    flyout = nil
                    state.section = .chat
                    state.showsPanel = false
                    chats.selection = conversation.id
                    state.draft.focus()
                } actions: {
                    actions(conversation)
                }
            }
        }
        .font(.callout)
    }
}

/// Agents, Meetings or Workflows, at the sidebar's top. The pages of Settings keep Agents picked.
private struct SidebarTabs: View {
    @Environment(AppState.self) private var state
    /// Icons only, one above the other.
    var narrow = false

    var body: some View {
        let layout = narrow ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 2))
        layout {
            tab("Agents", "person.2", .chat, picked: state.section != .meetings && state.section != .workflows)
            tab("Meetings", "person.2.wave.2", .meetings, picked: state.section == .meetings)
            tab("Workflows", "point.3.connected.trianglepath.dotted", .workflows, picked: state.section == .workflows)
        }
        .padding(EdgeInsets(top: 8, leading: narrow ? 14 : 10, bottom: 0, trailing: narrow ? 14 : 10))
    }

    private func tab(_ title: String, _ symbol: String, _ section: AppState.Section, picked: Bool) -> some View {
        Button { state.section = section } label: {
            VStack(spacing: 3) {
                Image(systemName: symbol).frame(height: 18)
                if !narrow { Text(title).font(.caption.weight(.medium)).lineLimit(1) }
            }
            .foregroundStyle(picked ? .primary : .secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .overlay(alignment: .topTrailing) {
                if section == .meetings && state.meetings.recording != nil {
                    Light(color: .red).padding(6).accessibilityLabel("Recording")
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .agentCard(selected: picked)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(picked ? .isSelected : [])
    }
}

/// Opens the pages of Settings, and shows how the server does.
private struct SettingsButton: View {
    @Environment(AppState.self) private var state
    var narrow = false

    var body: some View {
        Button {
            if !state.section.isSettings { state.section = .server }
        } label: {
            if narrow {
                Image(systemName: "gearshape").foregroundStyle(.secondary).frame(width: 36, height: 30).contentShape(.rect)
            } else {
                FooterLabel(symbol: "gearshape", title: "Settings") {
                    HStack(spacing: 6) {
                        indicator.frame(width: 12, height: 12)
                        // Cut at its end: a middle cut takes the model's name away.
                        Text(state.serverTitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
        }
        .buttonStyle(HoverStyle(padding: EdgeInsets()))
        .agentCard(selected: state.section.isSettings)
        .help(state.downloadStatus ?? state.status)
        .accessibilityLabel("Settings")
        .accessibilityValue(state.downloadStatus ?? state.status)
    }

    @ViewBuilder private var indicator: some View {
        if state.installer.running {
            if let progress = state.installer.progress, progress.total > 0 {
                Ring(fraction: progress.fraction, tint: Color.splash, size: 11)
            } else {
                ProgressView().controlSize(.mini)
            }
        } else {
            switch state.serverStatus.look {
            case .loading: ProgressView().controlSize(.mini)
            case .on: Light()
            case .asleep: Light(color: .splash.opacity(0.4))
            case .failed: Light(color: .red)
            case .off: Light(color: .secondary.opacity(0.5))
            }
        }
    }
}

/// A row at the sidebar's foot.
private struct FooterLabel<Trailing: View>: View {
    let symbol: String
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 18)
            Text(title)
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 8)
        .frame(height: 30)
        .contentShape(.rect)
    }
}

extension FooterLabel where Trailing == EmptyView {
    init(symbol: String, title: String) {
        self.init(symbol: symbol, title: title) { EmptyView() }
    }
}

/// The highlight of an agent: gray where it is selected, fainter under the pointer.
private struct AgentCard: ViewModifier {
    let selected: Bool
    @State private var hovering = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        content
            .background(.primary.opacity(selected ? 0.08 : hovering ? 0.04 : 0), in: shape)
            .onHover { hovering = $0 }
    }
}

private extension View {
    func agentCard(selected: Bool) -> some View { modifier(AgentCard(selected: selected)) }
}

/// The few words under an agent's name.
struct Tag: View {
    let text: String

    var body: some View {
        if !text.isEmpty {
            Text(text)
                .font(.caption2.weight(.medium))
                .lineLimit(1)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(.quaternary.opacity(0.6), in: .capsule)
        }
    }
}

private struct ChatRow<Actions: View>: View {
    let conversation: Conversation
    let open: Bool
    let answering: Bool
    let choose: () -> Void
    @ViewBuilder let actions: () -> Actions
    @State private var hovering = false

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 6) {
                if conversation.pinned != nil {
                    Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary).accessibilityLabel("Pinned")
                }
                Text(conversation.title.isEmpty ? "New Chat" : conversation.title)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if answering && !hovering {
                    ProgressView().controlSize(.mini).accessibilityLabel("Answering")
                }
            }
            .contentShape(.rect)
        }
        // The highlight stays while the pointer is on the menu's button.
        .buttonStyle(HoverStyle(padding: EdgeInsets(top: 5, leading: 8, bottom: 5, trailing: hovering ? 30 : 8), held: open,
                                hovered: hovering))
        .overlay(alignment: .trailing) {
            if hovering { RowMenuButton(trailing: 3, actions: actions) }
        }
        .onHover { hovering = $0 }
        .contextMenu(menuItems: actions)
        .accessibilityAddTraits(open ? .isSelected : [])
    }
}

extension AgentProfile {
    /// Its own tag, else what it is.
    var shownTag: String {
        let own = tag?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return !own.isEmpty ? own : isSplash ? "General" : ""
    }
}

extension AppState {
    /// The agent's chats, as the sidebar lists them.
    func conversations(of agent: UUID) -> [Conversation] {
        chats.conversations.filter { hub.agent($0.agent).id == agent }
    }

    /// Opens the agent's last chat, or a new one where it has none.
    func select(agent: UUID) {
        guard hub.agent(chats.agent).id != agent else { return }
        if let last = conversations(of: agent).max(by: { $0.updated < $1.updated }) {
            chats.selection = last.id
        } else {
            newChat(with: agent)
        }
    }

    func newChat(with agent: UUID) {
        newChat()
        chats.newAgent = agent == AgentProfile.splashID ? nil : agent
    }

    func addAgent() {
        var added = AgentProfile()
        var number = 1
        added.name = "New Agent"
        while hub.agents.contains(where: { $0.name == added.name }) {
            number += 1
            added.name = "New Agent \(number)"
        }
        hub.save(added)
        newChat(with: added.id)
        showPanel()
    }
}
