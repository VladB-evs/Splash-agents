import AppKit
import SwiftUI

private let cardSize = CGSize(width: 210, height: 84)

extension Workflow.Node.Kind {
    fileprivate var name: String {
        switch self {
        case .start: "Start"
        case .agent: "Agent"
        case .check: "Check (yes or no)"
        case .web: "Web"
        case .note: "Note"
        case .notify: "Notification"
        case .file: "Save to File"
        }
    }

    fileprivate var symbol: String {
        switch self {
        case .start: "play.circle.fill"
        case .agent: "person.crop.circle"
        case .check: "arrow.triangle.branch"
        case .web: "globe"
        case .note: "note.text"
        case .notify: "bell"
        case .file: "doc.text"
        }
    }

    /// The heading over the card's text field.
    fileprivate var field: String {
        switch self {
        case .start: ""
        case .agent: "Task"
        case .check: "Question"
        case .web: "Address or search"
        case .note: "Note"
        case .notify: "Message"
        case .file: "File path"
        }
    }

    /// What the card's text field asks for.
    fileprivate var prompt: String {
        switch self {
        case .start: ""
        case .agent: "What this agent must do here"
        case .check: "A question, such as: Is rain expected?"
        case .web: "A web address, or words to search for"
        case .note: "Text for the cards this note points to"
        case .notify: "Message. Empty shows the result."
        case .file: "File path. Empty saves in Documents."
        }
    }
}

/// The board of the picked workflow and the settings of it or of one card. The list is in the sidebar, or
/// here while the sidebar is minimized.
struct WorkflowsView: View {
    @Environment(AppState.self) private var state
    @State private var card: UUID?
    @State private var inspects = true

    private var store: WorkflowStore { state.workflows }
    private var workflow: Workflow? { store.workflow(store.selection) ?? store.workflows.first }

    var body: some View {
        VStack(spacing: 0) {
            if let approval = state.hub.approval {
                ApprovalCard(approval: approval).padding(.horizontal, 16).padding(.top, 8)
            }
            if let problem = store.problem {
                Text(problem).foregroundStyle(.red).padding(8)
            }
            if let workflow {
                HStack(spacing: 0) {
                    if !state.showsSidebar {
                        WorkflowList().frame(width: 200)
                        Hairline(.vertical)
                    }
                    WorkflowBoard(saved: workflow, card: $card, inspects: $inspects).id(workflow.id)
                    if inspects {
                        Hairline(.vertical)
                        Inspector(workflow: workflow, card: $card).frame(width: 280)
                    }
                }
            } else {
                ContentUnavailableView {
                    Label("No Workflows", systemImage: "point.3.connected.trianglepath.dotted")
                } description: {
                    Text("A workflow runs cards at a time you set. Make one here, or ask an agent in a chat.")
                } actions: {
                    Button("New Workflow") { store.addNew() }.buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // A click on a card shows its settings.
        .onChange(of: card) { _, card in
            if card != nil { inspects = true }
        }
    }
}

struct WorkflowList: View {
    @Environment(AppState.self) private var state

    private var store: WorkflowStore { state.workflows }

    var body: some View {
        let picked = store.workflow(store.selection)?.id ?? store.workflows.first?.id
        VStack(spacing: 8) {
            Button { store.addNew() } label: {
                Label("New Workflow", systemImage: "plus").frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            if store.workflows.isEmpty {
                Text("No workflows yet.").font(.callout).foregroundStyle(.secondary).padding(.top, 12)
            }
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(store.workflows) { item in
                        Button { store.selection = item.id } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name).lineLimit(1)
                                Text(line(for: item)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(HoverStyle(padding: EdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 8),
                                                held: item.id == picked))
                        .contextMenu {
                            Button("Delete Workflow", role: .destructive) { store.remove(item.id) }
                        }
                    }
                }
            }
        }
        .padding(10)
    }

    private func line(for item: Workflow) -> String {
        if store.running?.workflow == item.id { return "Running…" }
        if store.queued(item.id) { return "Waits to run" }
        if let next = item.schedule.next { return next.formatted(date: .abbreviated, time: .shortened) }
        return item.report?.failed == true ? "Did not finish" : "Not scheduled"
    }
}

extension WorkflowStore {
    fileprivate func addNew() {
        var new = Workflow()
        var number = 1
        while named(new.name) != nil {
            number += 1
            new.name = "New Workflow \(number)"
        }
        save(new)
        selection = new.id
    }
}

// MARK: Board

/// A board without edges: drag the background or scroll to move, pinch or ⌘-scroll to zoom. Drag from a
/// card's right dot to another card to draw an arrow, or to a free place to add a card there.
private struct WorkflowBoard: View {
    @Environment(AppState.self) private var state
    let saved: Workflow
    @Binding var card: UUID?
    @Binding var inspects: Bool
    /// The menu of a new card: the arrow's card and answer, and the new card's left edge on the board.
    @State private var adding: (from: UUID, branch: Bool?, at: CGPoint)?
    @State private var offset = CGSize.zero
    @State private var scale: CGFloat = 1
    @State private var panStart: CGSize?
    @State private var zoomStart: CGFloat?
    /// The card under a drag, and how far it went.
    @State private var drag: (node: UUID, by: CGSize)?
    /// The arrow being drawn: its card, its answer and the pointer.
    @State private var drawing: (from: UUID, branch: Bool?, to: CGPoint)?
    @State private var size = CGSize.zero
    @State private var hovering: CGPoint?
    @State private var monitor: Any?
    @State private var placed = false

    /// The workflow with the card under a drag where the pointer has it.
    private var workflow: Workflow {
        guard let drag, let index = saved.nodes.firstIndex(where: { $0.id == drag.node }) else { return saved }
        var moved = saved
        moved.nodes[index].x += drag.by.width / scale
        moved.nodes[index].y += drag.by.height / scale
        return moved
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            grid
                .contentShape(.rect)
                .onTapGesture {
                    card = nil
                    adding = nil
                }
                .gesture(pan)
            arrows.allowsHitTesting(false)
            ForEach(workflow.nodes) { node in
                nodeCard(node)
                    .scaleEffect(scale)
                    .position(screen(node.x, node.y))
            }
            ForEach(workflow.edges, id: \.self) { edge in
                if edge.from == card || edge.to == card, let ends = ends(of: edge) {
                    Button {
                        state.workflows.change(workflow.id) { $0.edges.removeAll { $0 == edge } }
                    } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 15))
                            .background(.background, in: .circle)
                    }
                    .buttonStyle(.plain)
                    .help("Remove Arrow")
                    .position(x: (ends.0.x + ends.1.x) / 2, y: (ends.0.y + ends.1.y) / 2)
                }
            }
            if let adding { newCardMenu(adding) }
        }
        .coordinateSpace(.named("board"))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .overlay(alignment: .topLeading) { addMenu.padding(10) }
        .overlay(alignment: .topTrailing) { inspectorButton.padding(10) }
        .overlay(alignment: .bottomTrailing) { zoomButtons.padding(10) }
        .onGeometryChange(for: CGSize.self, of: \.size) { new in
            size = new
            if !placed, new.width > 0 {
                placed = true
                center()
            }
        }
        .gesture(MagnifyGesture().onChanged { value in
            let start = zoomStart ?? scale
            zoomStart = start
            zoom(to: start * value.magnification, around: value.startLocation)
        }.onEnded { _ in zoomStart = nil })
        .onContinuousHover(coordinateSpace: .local) { phase in
            if case .active(let point) = phase { hovering = point } else { hovering = nil }
        }
        .onAppear {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
                guard let point = hovering else { return event }
                if event.modifierFlags.contains(.command) {
                    zoom(to: scale * (1 + event.scrollingDeltaY / 200), around: point)
                } else {
                    let step: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10
                    offset.width += event.scrollingDeltaX * step
                    offset.height += event.scrollingDeltaY * step
                }
                return nil
            }
        }
        .onDisappear {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }

    private func screen(_ x: Double, _ y: Double) -> CGPoint {
        CGPoint(x: x * scale + offset.width, y: y * scale + offset.height)
    }

    private func world(_ point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - offset.width) / scale, y: (point.y - offset.height) / scale)
    }

    /// Puts all the cards in the middle of the view, smaller if they need it.
    private func center() {
        let xs = workflow.nodes.map(\.x), ys = workflow.nodes.map(\.y)
        let wide = (xs.max() ?? 0) - (xs.min() ?? 0) + cardSize.width + 60
        let high = (ys.max() ?? 0) - (ys.min() ?? 0) + cardSize.height + 120
        scale = max(min(1, size.width / wide, size.height / high), 0.3)
        let x = ((xs.min() ?? 0) + (xs.max() ?? 0)) / 2, y = ((ys.min() ?? 0) + (ys.max() ?? 0)) / 2
        offset = CGSize(width: size.width / 2 - x * scale, height: size.height / 2 - y * scale)
    }

    private func zoom(to new: CGFloat, around point: CGPoint) {
        let fixed = world(point)
        scale = min(max(new, 0.3), 2)
        offset = CGSize(width: point.x - fixed.x * scale, height: point.y - fixed.y * scale)
    }

    private var pan: some Gesture {
        DragGesture()
            .onChanged { value in
                let start = panStart ?? offset
                panStart = start
                offset = CGSize(width: start.width + value.translation.width, height: start.height + value.translation.height)
            }
            .onEnded { _ in panStart = nil }
    }

    private var grid: some View {
        Canvas { context, size in
            let step = 24 * scale
            var x = offset.width.truncatingRemainder(dividingBy: step)
            while x < size.width {
                var y = offset.height.truncatingRemainder(dividingBy: step)
                while y < size.height {
                    context.fill(Path(ellipseIn: CGRect(x: x, y: y, width: 1.5, height: 1.5)), with: .color(.secondary.opacity(0.3)))
                    y += step
                }
                x += step
            }
        }
    }

    /// A check card has a dot for yes and one for no.
    private func output(of node: Workflow.Node, branch: Bool?) -> CGPoint {
        screen(node.x + cardSize.width / 2, node.y + (branch == nil ? 0 : branch == true ? -18 : 18))
    }

    private func ends(of edge: Workflow.Edge) -> (CGPoint, CGPoint)? {
        guard let from = workflow.node(edge.from), let to = workflow.node(edge.to) else { return nil }
        return (output(of: from, branch: edge.branch), screen(to.x - cardSize.width / 2, to.y))
    }

    private var arrows: some View {
        Canvas { context, _ in
            var lines = workflow.edges.compactMap { edge in ends(of: edge).map { (from: $0.0, to: $0.1, picked: edge.from == card || edge.to == card) } }
            if let drawing, let from = workflow.node(drawing.from) {
                lines.append((output(of: from, branch: drawing.branch), drawing.to, true))
            }
            if let adding, let from = workflow.node(adding.from) {
                lines.append((output(of: from, branch: adding.branch), screen(adding.at.x, adding.at.y), true))
            }
            for line in lines {
                let bend = max(abs(line.to.x - line.from.x) / 2, 50 * scale)
                var path = Path()
                path.move(to: line.from)
                path.addCurve(to: line.to, control1: CGPoint(x: line.from.x + bend, y: line.from.y),
                              control2: CGPoint(x: line.to.x - bend, y: line.to.y))
                let color: Color = line.picked ? .accentColor : .secondary
                context.stroke(path, with: .color(color), lineWidth: 1.5)
                var head = Path()
                let length = 9 * scale
                head.move(to: line.to)
                head.addLine(to: CGPoint(x: line.to.x - length, y: line.to.y - length * 0.6))
                head.addLine(to: CGPoint(x: line.to.x - length, y: line.to.y + length * 0.6))
                head.closeSubpath()
                context.fill(head, with: .color(color))
            }
        }
    }

    private func nodeCard(_ node: Workflow.Node) -> some View {
        let running = state.workflows.running.map { $0.workflow == workflow.id && $0.node == node.id } ?? false
        let last = workflow.report?.steps.first { $0.id == node.id }
        let targeted = drawing.map { target(at: $0.to)?.id == node.id && workflow.canConnect($0.from, to: node.id) } ?? false
        let marked = card == node.id || running || targeted
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: node.kind.symbol).foregroundStyle(.tint)
                Text(state.title(of: node)).font(.callout.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 0)
                if running {
                    ProgressView().controlSize(.small)
                } else if let last {
                    Image(systemName: last.failed ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(last.failed ? .red : .green)
                        .help(String(last.text.prefix(300)))
                }
            }
            Text(node.kind == .start ? startLine : node.text.isEmpty ? node.kind.prompt : node.text)
                .font(.caption)
                .foregroundStyle(node.text.isEmpty ? .tertiary : .secondary)
                .lineLimit(2)
            if node.kind == .agent || node.kind == .check, let model = node.model {
                Text(state.displayName(of: model)).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            }
        }
        .padding(10)
        .frame(width: cardSize.width, height: cardSize.height, alignment: .topLeading)
        .background(.background, in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(marked ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), lineWidth: marked ? 2 : 1))
        .shadow(color: .black.opacity(0.08), radius: 4, y: 2)
        .contentShape(.rect(cornerRadius: 10))
        .onTapGesture { card = node.id }
        .gesture(move(node))
        .contextMenu {
            if node.kind != .start {
                Button("Delete Card", role: .destructive) {
                    state.workflows.change(workflow.id) { $0.remove(node: node.id) }
                    card = nil
                }
            }
        }
        .overlay(alignment: .trailing) {
            if node.kind == .check {
                VStack(spacing: 8) {
                    dot(node, branch: true)
                    dot(node, branch: false)
                }
                .offset(x: 14)
            } else if node.kind != .notify {
                dot(node, branch: nil).offset(x: 14)
            }
        }
    }

    private var startLine: String {
        guard let next = workflow.schedule.next else { return "Runs when you click Run Now" }
        return next.formatted(date: .abbreviated, time: .shortened)
    }

    private func move(_ node: Workflow.Node) -> some Gesture {
        DragGesture(coordinateSpace: .named("board"))
            .onChanged { drag = (node.id, $0.translation) }
            .onEnded { _ in
                let moved = workflow
                drag = nil
                state.workflows.save(moved)
            }
    }

    private func dot(_ node: Workflow.Node, branch: Bool?) -> some View {
        Circle()
            .fill(branch == nil ? Color.accentColor : branch == true ? .green : .red)
            .frame(width: 16, height: 16)
            .overlay(Image(systemName: "plus").font(.system(size: 9, weight: .bold)).foregroundStyle(.white))
            .overlay(Circle().strokeBorder(.background, lineWidth: 1.5))
            .padding(6)
            .contentShape(.circle)
            .help((branch == nil ? "" : branch == true ? "Yes. " : "No. ") + "Drag to a card, or to a free place to add one")
            .highPriorityGesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("board"))
                .onChanged { value in
                    adding = nil
                    if hypot(value.translation.width, value.translation.height) > 4 {
                        drawing = (node.id, branch, value.location)
                    }
                }
                .onEnded { value in
                    let dragged = drawing != nil
                    drawing = nil
                    if !dragged {
                        // A click adds the next card beside this one.
                        let y = node.y + (branch == nil ? 0 : branch == true ? -60 : 60)
                        adding = (node.id, branch, CGPoint(x: node.x + cardSize.width / 2 + 80, y: y))
                    } else if let target = target(at: value.location) {
                        state.workflows.change(workflow.id) { $0.connect(node.id, to: target.id, branch: branch) }
                    } else {
                        adding = (node.id, branch, world(value.location))
                    }
                })
    }

    /// The card at a point of the view.
    private func target(at location: CGPoint) -> Workflow.Node? {
        let point = world(location)
        return workflow.nodes.last { abs($0.x - point.x) <= cardSize.width / 2 && abs($0.y - point.y) <= cardSize.height / 2 }
    }

    private func newCardMenu(_ pending: (from: UUID, branch: Bool?, at: CGPoint)) -> some View {
        let kinds = Workflow.Node.Kind.allCases.filter { $0 != .start && $0 != .note }
        let menu = CGSize(width: 190, height: CGFloat(kinds.count) * 28 + 12)
        let point = screen(pending.at.x, pending.at.y)
        // Inside the view, also when the arrow ends near its edge.
        let x = max(8, min(point.x + 6, size.width - menu.width - 8))
        let y = max(8, min(point.y - 20, size.height - menu.height - 8))
        return VStack(spacing: 0) {
            ForEach(kinds, id: \.self) { kind in
                Button {
                    add(kind, after: pending)
                } label: {
                    Label(kind.name, systemImage: kind.symbol).frame(maxWidth: .infinity, alignment: .leading).frame(height: 20)
                }
                .buttonStyle(.hoverRow)
            }
        }
        .padding(6)
        .frame(width: menu.width)
        .floating()
        .background {
            Button("Cancel") { adding = nil }.keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true)
        }
        .offset(x: x, y: y)
    }

    private var addMenu: some View {
        Menu {
            ForEach(Workflow.Node.Kind.allCases.filter { $0 != .start }, id: \.self) { kind in
                Button(kind.name, systemImage: kind.symbol) { add(kind) }
            }
        } label: {
            Label("Add Card", systemImage: "plus").padding(.horizontal, 6).frame(height: 28)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.hoverFlush)
        .fixedSize()
        .padding(3)
        .floating()
    }

    /// Puts a card in the middle of the view.
    private func add(_ kind: Workflow.Node.Kind) {
        add(kind, at: world(CGPoint(x: size.width / 2, y: size.height / 2)))
    }

    /// Puts a card at the end of a new arrow.
    private func add(_ kind: Workflow.Node.Kind, after pending: (from: UUID, branch: Bool?, at: CGPoint)) {
        adding = nil
        add(kind, at: CGPoint(x: pending.at.x + cardSize.width / 2, y: pending.at.y), from: (pending.from, pending.branch))
    }

    private func add(_ kind: Workflow.Node.Kind, at point: CGPoint, from: (node: UUID, branch: Bool?)? = nil) {
        var point = point
        // Not on top of a card that is there.
        while workflow.nodes.contains(where: { abs($0.x - point.x) < cardSize.width && abs($0.y - point.y) < cardSize.height }) {
            point.y += cardSize.height + 24
        }
        let node = Workflow.Node(kind: kind, x: point.x, y: point.y)
        state.workflows.change(workflow.id) {
            $0.nodes.append(node)
            if let from { $0.connect(from.node, to: node.id, branch: from.branch) }
        }
        card = node.id
    }

    private var zoomButtons: some View {
        let middle = CGPoint(x: size.width / 2, y: size.height / 2)
        return HStack(spacing: 2) {
            control("Zoom Out", "minus") { zoom(to: scale / 1.2, around: middle) }
            Button { zoom(to: 1, around: middle) } label: {
                Text(scale, format: .percent.precision(.fractionLength(0))).monospacedDigit().frame(width: 46, height: 28)
            }
            .buttonStyle(.hoverFlush)
            .help("Zoom to 100%")
            control("Zoom In", "plus") { zoom(to: scale * 1.2, around: middle) }
            Divider().frame(height: 16).padding(.horizontal, 2)
            control("Show All Cards", "arrow.up.left.and.arrow.down.right", action: center)
        }
        .padding(3)
        .floating()
    }

    private var inspectorButton: some View {
        control(inspects ? "Hide Settings" : "Show Settings", "sidebar.right") { inspects.toggle() }
            .padding(3)
            .floating()
    }

    /// An icon button with a square that is easy to hit.
    private func control(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 28, height: 28).contentShape(.rect)
        }
        .buttonStyle(.hoverFlush)
        .help(title)
        .accessibilityLabel(title)
    }
}

extension View {
    /// The surface of a control that lies on the board.
    fileprivate func floating() -> some View {
        background(.background, in: .rect(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
            .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
    }
}

// MARK: Settings

/// The picked card's settings, or the workflow's. Its name stays on top and Run Now stays at the bottom.
private struct Inspector: View {
    @Environment(AppState.self) private var state
    let workflow: Workflow
    @Binding var card: UUID?

    private var store: WorkflowStore { state.workflows }

    var body: some View {
        let node = card.flatMap(workflow.node).flatMap { $0.kind == .start ? nil : $0 }
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if let node {
                    Image(systemName: node.kind.symbol).foregroundStyle(.tint)
                    Text(node.kind.name).font(.headline)
                    Spacer(minLength: 0)
                    Button { card = nil } label: {
                        Image(systemName: "xmark").frame(width: 24, height: 24)
                    }
                    .buttonStyle(.hoverFlush)
                    .help("Back to the Workflow")
                    .accessibilityLabel("Back to the Workflow")
                } else {
                    TextField("Name", text: Binding {
                        store.workflow(workflow.id)?.name ?? workflow.name
                    } set: { name in
                        store.change(workflow.id) { $0.name = name }
                    })
                    .textFieldStyle(.plain)
                    .font(.title3.weight(.semibold))
                }
            }
            .frame(height: 28)
            .padding(EdgeInsets(top: 10, leading: 14, bottom: 8, trailing: 12))
            Hairline(.horizontal)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let node {
                        NodeSettings(workflow: workflow.id, node: node) { card = nil }.id(node.id)
                    } else {
                        WorkflowSettings(workflow: workflow) { card = $0 }.id(workflow.id)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Hairline(.horizontal)
            runButton.padding(12)
        }
    }

    @ViewBuilder private var runButton: some View {
        let queued = store.queued(workflow.id)
        VStack(spacing: 6) {
            if store.running?.workflow == workflow.id {
                Button { store.stop() } label: {
                    Label("Stop", systemImage: "stop.fill").frame(maxWidth: .infinity)
                }
            } else {
                Button {
                    Notifications.shared.allow()
                    store.runNow(workflow.id)
                } label: {
                    Label("Run Now", systemImage: "play.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(queued)
            }
            if queued {
                Text("It starts when no chat or other run uses the model.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .controlSize(.large)
    }
}

/// A heading with what it covers.
private struct Part<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A field of some lines, where Return starts a new line.
private struct Editor: View {
    let prompt: String
    @Binding var text: String
    var height: CGFloat = 110
    var focused = false
    @FocusState private var focus: Bool

    var body: some View {
        TextEditor(text: $text)
            .focused($focus)
            .font(.body)
            .scrollContentBackground(.hidden)
            .padding(EdgeInsets(top: 6, leading: 3, bottom: 6, trailing: 3))
            .frame(height: height)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(prompt).foregroundStyle(.tertiary)
                        .padding(EdgeInsets(top: 6, leading: 8, bottom: 0, trailing: 8))
                        .allowsHitTesting(false)
                }
            }
            .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(focus ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary)))
            .accessibilityLabel(prompt)
            .onAppear { focus = focused }
    }
}

private struct NodeSettings: View {
    @Environment(AppState.self) private var state
    let workflow: UUID
    let node: Workflow.Node
    let deleted: () -> Void

    var body: some View {
        if node.kind == .agent || node.kind == .check {
            Part("Runs with") {
                Picker("Agent", selection: binding(\.agent)) {
                    ForEach(state.hub.agents) { agent in
                        Text(agent.name).tag(agent.isSplash ? nil : Optional(agent.id))
                    }
                }
                Picker("Model", selection: binding(\.model)) {
                    Text("Agent’s model").tag(String?.none)
                    ForEach(state.installed) { model in
                        Text(state.displayName(of: model.id)).tag(Optional(model.id))
                    }
                }
            }
        }
        Part(node.kind.field) {
            Editor(prompt: node.kind.prompt, text: binding(\.text), focused: node.text.isEmpty)
            if node.kind == .agent, !state.hub.agent(node.agent).instructions.isEmpty {
                Text("The agent keeps its own instructions. Add what it must do here.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        if let step = state.workflows.workflow(workflow)?.report?.steps.first(where: { $0.id == node.id }) {
            Part("Last result") {
                Text(step.text).font(.callout).textSelection(.enabled).foregroundStyle(step.failed ? .red : .primary)
            }
        }
        Button("Delete Card", systemImage: "trash", role: .destructive) {
            state.workflows.change(workflow) { $0.remove(node: node.id) }
            deleted()
        }
        .buttonStyle(.hoverFlush)
        .foregroundStyle(.red)
    }

    private func binding<Value>(_ key: WritableKeyPath<Workflow.Node, Value>) -> Binding<Value> {
        Binding {
            state.workflows.workflow(workflow)?.node(node.id)?[keyPath: key] ?? node[keyPath: key]
        } set: { value in
            state.workflows.change(workflow) {
                guard let index = $0.nodes.firstIndex(where: { $0.id == node.id }) else { return }
                $0.nodes[index][keyPath: key] = value
            }
        }
    }
}

private struct WorkflowSettings: View {
    @Environment(AppState.self) private var state
    let workflow: Workflow
    /// Shows one card of the last run.
    let show: (UUID) -> Void

    private var store: WorkflowStore { state.workflows }

    /// Off and how often, as one choice.
    private var repeats: Binding<Workflow.Schedule.Repeat?> {
        Binding {
            workflow.schedule.next == nil ? nil : workflow.schedule.repeats
        } set: { choice in
            if choice != nil { Notifications.shared.allow() }
            store.change(workflow.id) {
                guard let choice else { return $0.schedule.next = nil }
                $0.schedule.repeats = choice
                if $0.schedule.next == nil { $0.schedule.next = Date.now.addingTimeInterval(3600) }
            }
        }
    }

    var body: some View {
        Part("Schedule") {
            Picker("Schedule", selection: repeats) {
                Text("Off").tag(Workflow.Schedule.Repeat?.none)
                Text("Once").tag(Optional(Workflow.Schedule.Repeat.once))
                Text("Daily").tag(Optional(Workflow.Schedule.Repeat.daily))
                Text("Weekly").tag(Optional(Workflow.Schedule.Repeat.weekly))
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if let next = workflow.schedule.next {
                DatePicker("Next run", selection: Binding { next } set: { date in
                    store.change(workflow.id) { $0.schedule.next = date }
                }, in: min(next, .now)...)
                Text("Splash must be open. A closed or sleeping Mac runs it late, after it wakes.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        Part("Context") {
            Editor(prompt: "Facts that every agent card must know", text: binding(\.context), height: 90)
            Text("A run uses reading tools and the tools you set to “Always Allow”. It refuses all others.")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let report = workflow.report, store.running?.workflow != workflow.id {
            Part("Last run, \(report.date.formatted(date: .abbreviated, time: .shortened))") {
                if let problem = report.problem { Text(problem).font(.callout).foregroundStyle(.red) }
                VStack(spacing: 2) {
                    ForEach(report.steps) { step in
                        // The card shows the whole result.
                        Button { show(step.id) } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: step.failed ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                                    .foregroundStyle(step.failed ? .red : .green)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(step.title).lineLimit(1)
                                    Text(step.text).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                }
                                Spacer(minLength: 0)
                            }
                        }
                        .buttonStyle(.hoverRow)
                        .disabled(workflow.node(step.id) == nil)
                    }
                }
                .padding(.horizontal, -8)
            }
        }
    }

    private func binding<Value>(_ key: WritableKeyPath<Workflow, Value>) -> Binding<Value> {
        Binding {
            store.workflow(workflow.id)?[keyPath: key] ?? workflow[keyPath: key]
        } set: { value in
            store.change(workflow.id) { $0[keyPath: key] = value }
        }
    }
}
