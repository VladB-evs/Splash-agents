import SwiftUI

/// The composer's width: `main`'s max-width in page.css.
private let column: CGFloat = 680

/// The agents' sidebar beside the open conversation and its agent's settings, or beside the Server or the MCP servers.
struct ChatScreen: View {
    @Environment(AppState.self) private var state
    @State private var renaming: Conversation?
    @State private var name = ""
    @State private var deletion: ChatDeletion?
    /// Kept while a new chat has no title, so that the next title starts in its place.
    @State private var titlePlace: TitlePlace?
    /// The Meetings or Workflows tab minimized the sidebar.
    @State private var minimized = false
    /// Where the toolbar's items start after the sidebar's button; without the window's buttons, as in full screen, it is less.
    @State private var toolbarStart: CGFloat = 128

    var body: some View {
        WithSidebar {
            AgentSidebar(deletion: $deletion, actions: actions)
        } rail: {
            AgentSidebar(narrow: true, deletion: $deletion, actions: actions)
        } content: {
            VStack(spacing: 0) {
                if let voice = state.voice, !state.voiceShows || state.showsPanel {
                    VoiceBar(voice: voice)
                }
                switch state.section {
                case .chat:
                    // The agent's settings take the chat's place.
                    if state.showsPanel {
                        AgentPanel()
                    } else if state.voiceShows, let voice = state.voice {
                        VoiceView(voice: voice)
                    } else {
                        ConversationView()
                    }
                case .server: ServerView()
                case .mcp: ServersPage()
                case .memory: MemoryPage()
                case .voice: VoicePage()
                case .dictation: DictationPage()
                case .terminal: TerminalPage()
                case .meetings: MeetingsView()
                case .workflows:
                    ContentUnavailableView("Under Construction", systemImage: "hammer",
                                           description: Text("Workflows are not ready."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        // One surface from the window's top, with one line under the whole toolbar.
        // A page of Settings scrolls under the toolbar: a solid fill hides it there.
        .overlay(alignment: .top) {
            if state.section != .chat || state.showsPanel {
                Color.clear.frame(height: 0).background(.background)
            }
        }
        .toolbarLine()
        // The meetings and the workflows need the room. After them the sidebar is as it was.
        .onChange(of: state.section) { _, section in
            if section == .meetings || section == .workflows {
                guard state.showsSidebar else { return }
                minimized = true
                state.toggleSidebar()
            } else if minimized {
                minimized = false
                if !state.showsSidebar { state.toggleSidebar() }
            }
        }
        .background(.background)
        .toolbar {
            // The pages of Settings.
            if state.section.isSettings {
                // The window's flexible space before the tabs and the one after them center the tabs between
                // the toolbar's ends. What the sidebar takes more or less than the toolbar's start goes to one end.
                let room = (state.showsSidebar ? sidebarWidth : railWidth) + 1 + toolbarMargin - toolbarStart
                if room > 0 {
                    ToolbarItem(placement: .navigation) {
                        Color.clear.frame(width: room, height: 16).background(ToolbarProbe { toolbarStart = $0.x })
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
                ToolbarItem {
                    Segments(selected: state.section, pick: { state.section = $0 }, segments: [
                        .init(title: "Server", value: .server),
                        .init(title: "MCP Servers", value: .mcp),
                        .init(title: "Memory", value: .memory),
                        .init(title: "Voice", value: .voice),
                        .init(title: "Dictation", value: .dictation),
                        .init(title: "Terminal and Logs", value: .terminal),
                    ])
                }
                .sharedBackgroundVisibility(.hidden)
                ToolbarSpacer(.flexible)
                if room < 0 {
                    ToolbarItem { Color.clear.frame(width: -room, height: 16) }
                        .sharedBackgroundVisibility(.hidden)
                }
            }
            if state.section == .chat, !state.showsPanel, let open = state.chats.current, !open.messages.isEmpty {
                ToolbarItem(placement: .navigation) {
                    ChatTitle(conversation: open, place: $titlePlace) { actions(for: open) }
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .alert("Rename Chat", isPresented: Binding(
            get: { renaming != nil }, set: { if !$0 { renaming = nil } }
        ), presenting: renaming) { conversation in
            TextField("Name", text: $name)
            Button("Rename") { state.chats.rename(conversation.id, to: name) }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(deletion?.title ?? "", isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), presenting: deletion) { deletion in
            Button("Delete", role: .destructive) {
                state.delete(deletion.ids)
            }
        } message: { deletion in
            Text(deletion.message)
        }
    }

    @ViewBuilder private func actions(for conversation: Conversation) -> some View {
        Button(conversation.pinned == nil ? "Pin" : "Unpin") { state.chats.pin(conversation.id, conversation.pinned == nil) }
        Button("Rename…") {
            name = conversation.title
            renaming = conversation
        }
        Button("Delete…", role: .destructive) { deletion = ChatDeletion([conversation]) }
    }
}

/// The open chat's title, lined up with the sidebar's divider while the sidebar shows; it opens the chat's menu.
private struct ChatTitle<Actions: View>: View {
    @Environment(AppState.self) private var state
    let conversation: Conversation
    /// Until this is known, the title doesn't show.
    @Binding var place: TitlePlace?
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        // The room goes before the separator or after the title, so that the item keeps its size as the sidebar slides.
        let room = max(0, sidebarWidth - (place?.x ?? sidebarWidth))
        let before = state.showsSidebar ? room : 0
        // The title truncates to what the window leaves before the toolbar's buttons at their widest.
        let window = place?.window ?? leastWindowWidth
        WholePoints {
            HStack(spacing: 8) {
                Color.clear.frame(width: 1, height: 16)
                menu.frame(maxWidth: min(360, window - sidebarWidth - 9 - toolbarEnd),
                           alignment: .leading)
            }
            .padding(.leading, before)
            .padding(.trailing, room - before)
        }
        // The toolbar sizes the item to its content only at a fixed size.
        .fixedSize()
        // The title fades in only after the toolbar has sized the item.
        .animation(Motion.settle, value: place == nil)
        .animation(Motion.settle?.delay(Motion.settleSeconds)) { $0.opacity(place == nil ? 0 : 1) }
        .background(ToolbarProbe { place = $0 })
        .animation(Motion.settle, value: state.showsSidebar)
    }

    private var menu: some View {
        Menu(content: actions) {
            HStack(spacing: 5) {
                Text(conversation.title.isEmpty ? "New Chat" : conversation.title)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
        .menuStyle(.button)
        .buttonStyle(HoverStyle(padding: EdgeInsets()))
        .menuIndicator(.hidden)
        .help("Pin, Rename or Delete This Chat")
        .accessibilityLabel(conversation.title.isEmpty ? "New Chat" : conversation.title)
        .accessibilityHint("Pins, renames or deletes this chat")
    }
}

/// Where the toolbar puts the open chat's title in its window, and the window's width.
struct TitlePlace: Equatable {
    let x: CGFloat
    let window: CGFloat
}

/// The width of the toolbar's end: a flexible space and the agent settings' button (36), with gaps of 8.
private let toolbarEnd: CGFloat = 8 + 36 + 8 + 8

/// What the toolbar leaves free at its end.
private let toolbarMargin: CGFloat = 4

/// The window's least width (`MainView`).
private let leastWindowWidth: CGFloat = 800

/// In whole points: the toolbar rounds an item's slot up and centers the item in it, so a fraction would move the title.
private struct WholePoints: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(proposal) ?? .zero
        return CGSize(width: size.width.rounded(.up), height: size.height.rounded(.up))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: proposal)
    }
}

/// Reports where a toolbar item lies in its window, and lays the toolbar out again as the item's content changes size.
private struct ToolbarProbe: NSViewRepresentable {
    let report: @MainActor (TitlePlace) -> Void

    func makeNSView(context: Context) -> Probe { Probe(report: report) }

    func updateNSView(_ probe: Probe, context: Context) { probe.report = report }

    final class Probe: NSView {
        var report: @MainActor (TitlePlace) -> Void
        private var told: TitlePlace?

        init(report: @escaping @MainActor (TitlePlace) -> Void) {
            self.report = report
            super.init(frame: .zero)
            for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification, NSWindow.didResizeNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(moved), name: name, object: nil)
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func setFrameSize(_ size: NSSize) {
            let resized = size != frame.size
            super.setFrameSize(size)
            guard resized, window != nil else { return }
            var view = superview
            while let ancestor = view {
                ancestor.needsLayout = true
                view = ancestor.superview
            }
        }

        override func layout() {
            super.layout()
            if told == nil { tell() }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            told = nil
            needsLayout = true
        }

        @objc private func moved(_ notification: Notification) { tell() }

        private func tell() {
            guard let window else { return }
            let place = TitlePlace(x: convert(bounds, to: nil).minX, window: window.frame.width)
            guard place != told else { return }
            told = place
            Task { @MainActor [report] in report(place) }
        }
    }
}

struct ChatDeletion {
    let ids: Set<UUID>
    let title: String
    let message: String

    init(_ chats: [Conversation]) {
        ids = Set(chats.map(\.id))
        if chats.count == 1 {
            title = "Delete this chat?"
            message = "“\(chats[0].title)” will be deleted from this Mac."
        } else {
            title = "Delete \(chats.count) chats?"
            message = "They will be deleted from this Mac."
        }
    }
}

struct ChatSection: Identifiable {
    enum Group: CaseIterable {
        case pinned, today, yesterday, week, month, older

        var title: String {
            switch self {
            case .pinned: "Pinned"
            case .today: "Today"
            case .yesterday: "Yesterday"
            case .week: "Previous 7 Days"
            case .month: "Previous 30 Days"
            case .older: "Older"
            }
        }
    }

    let group: Group
    let chats: [Conversation]
    var id: Group { group }

    /// The groups of `conversations`, the last pinned first, then by the day each changed last.
    static func of(_ conversations: [Conversation], now: Date, calendar: Calendar = .current) -> [ChatSection] {
        let today = calendar.startOfDay(for: now)
        let grouped = Dictionary(grouping: conversations) { conversation -> Group in
            guard conversation.pinned == nil else { return .pinned }
            let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: conversation.updated), to: today).day ?? 0
            return switch days {
            case ...0: .today
            case 1: .yesterday
            case 2...7: .week
            case 8...30: .month
            default: .older
            }
        }
        return Group.allCases.compactMap { group in
            grouped[group].map { chats in
                ChatSection(group: group, chats: group == .pinned ? chats.sorted { $0.pinned ?? .distantPast > $1.pinned ?? .distantPast } : chats)
            }
        }
    }
}

/// The open conversation, its transcript a web page (`Transcript`), over the composer.
private struct ConversationView: View {
    @Environment(AppState.self) private var state

    var body: some View {
        let shown = state.chats.current.flatMap { $0.messages.isEmpty ? nil : $0 }
        ChatColumn(newChat: shown == nil) {
            if let conversation = shown {
                LiveTranscript(page: page(conversation))
                    .transition(Motion.comingAndGoing)
            } else {
                VStack(spacing: 0) {
                    StatusMark(look: state.serverStatus.look, since: state.server.since, size: 44)
                    Text(state.serverStatus.note ?? "")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 32)
                        .frame(height: 28)
                }
                .transition(Motion.comingAndGoing)
            }
            // One composer either way, so that its text view keeps what the input method composes.
            footer
        }
        .animation(Motion.settle, value: shown == nil)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // A terminal that shows keeps the keyboard.
        .onAppear { if !state.terminalShows { state.draft.focus() } }
    }

    /// The composer, standing on its foot, which the column places.
    private var footer: some View {
        Composer(draft: state.draft)
            .frame(maxWidth: column)
            .padding(.horizontal, 32)
            .padding(.bottom, 24)
            .fixedSize(horizontal: false, vertical: true)
            // As wide as the column, so that its foot starts on a whole point in a column of an odd width.
            .frame(maxWidth: .infinity)
            .frame(height: 0, alignment: .bottom)
            // Its parts move with it as one.
            .geometryGroup()
    }

    private func page(_ conversation: Conversation) -> TranscriptPage {
        let server = state.server
        let askAgain = TranscriptPage.AskAgain(enabled: server.answers && state.chats.streaming == nil,
                                               help: "Ask \(server.model.map(state.displayName(of:)) ?? "the model") Again")
        return TranscriptPage(conversation, askAgain: askAgain, name: state.displayName(of:))
    }
}

/// The composer under the transcript, or in the middle under the mark, where what comes over its text doesn't move it.
private struct ChatColumn: Layout {
    let newChat: Bool

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let composer = subviews.last else { return }
        let pages = subviews.dropLast()
        let width = ProposedViewSize(width: bounds.width, height: nil)
        let reach = composer.dimensions(in: width)
        let height = -reach[.composerTop], plain = -reach[.composerPlain]
        var foot = bounds.maxY
        if newChat {
            let mark = pages.map { $0.sizeThatFits(width).height }.max() ?? 0
            let room = max(0, bounds.height - mark - plain)
            foot = min(bounds.maxY, max(bounds.minY + mark + height, bounds.minY + room / 3 + mark + plain))
        }
        composer.place(at: CGPoint(x: bounds.midX, y: foot), anchor: .top, proposal: width)
        for page in pages {
            if newChat {
                page.place(at: CGPoint(x: bounds.midX, y: foot - height), anchor: .bottom, proposal: width)
            } else {
                let left = max(0, foot - height - bounds.minY)
                page.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: left))
            }
        }
    }

    // No guides of its own, which would otherwise be looked for in the transcript.
    func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout ()) -> CGFloat? { nil }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout ()) -> CGFloat? { nil }
}

extension VerticalAlignment {
    static let composerTop = VerticalAlignment(ComposerTop.self)
    /// Where the composer's top would be with nothing over its text.
    static let composerPlain = VerticalAlignment(ComposerPlain.self)

    private enum ComposerTop: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat { context[.top] }
    }

    private enum ComposerPlain: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat { context[.top] }
    }
}

/// The one view that reads the streaming reply, so that a flush of it draws the transcript alone.
private struct LiveTranscript: View {
    @Environment(AppState.self) private var state
    let page: TranscriptPage

    var body: some View {
        let reply = state.chats.reply.flatMap { $0.conversation == page.id ? $0 : nil }
        TranscriptView(transcript: state.transcript, page: page, reply: reply.map {
            TranscriptMessage($0.message, live: $0.live, asleep: state.server.asleep, name: state.displayName(of:))
        })
    }
}
