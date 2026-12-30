import AppKit
import QuartzCore
import SwiftUI

/// The panel at the bottom of the screen. It never takes the keyboard from the app in front.
@MainActor
final class DictationPanel {
    private final class Host: NSHostingView<DictationView> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private let panel: NSPanel

    init(_ dictation: Dictation) {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 240),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.contentView = Host(rootView: DictationView(dictation: dictation))
    }

    /// Grows with each `show`, so that an earlier `hide` closes nothing.
    private var shows = 0
    private static let slide: CGFloat = 40

    /// Slides the panel up on the screen with the pointer.
    func show() {
        shows += 1
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        var frame = panel.frame
        frame.origin = NSPoint(x: area.midX - frame.width / 2, y: area.minY + 8)
        if !panel.isVisible {
            panel.alphaValue = 0
            panel.setFrame(frame.offsetBy(dx: 0, dy: -Self.slide), display: false)
        }
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(frame, display: true)
            panel.animator().alphaValue = 1
        }
    }

    func hide() {
        guard panel.isVisible else { return }
        let closing = shows
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            panel.animator().setFrame(panel.frame.offsetBy(dx: 0, dy: -Self.slide), display: true)
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                if let self, closing == self.shows { self.panel.orderOut(nil) }
            }
        }
    }
}

/// What the panel shows: the words as they come, or why they were not pasted.
struct DictationView: View {
    let dictation: Dictation
    /// The height of all the words, and of the three lines that show.
    @State private var height: CGFloat = 0
    @State private var box: CGFloat = 0

    var body: some View {
        content
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(width: 400)
            .glassEffect(.regular, in: .rect(cornerRadius: 18))
            .padding(.bottom, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }

    @ViewBuilder private var content: some View {
        switch dictation.phase {
        case .idle: EmptyView()
        case .listening, .writing, .cleaning: live
        case .unpasted(let words, let reason):
            VStack(alignment: .leading, spacing: 10) {
                Text("We didn’t catch a paste").font(.headline)
                Text(reason).font(.callout).foregroundStyle(.secondary)
                // The first three lines; Copy takes them all.
                Text(words).lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    Spacer()
                    Button("Cancel") { dictation.cancel() }
                    if !Paste.allowed { Button("Allow Pasting…") { Paste.openSettings() } }
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(words, forType: .string)
                        dictation.cancel()
                    }
                    .buttonStyle(.borderedProminent)
                }
                countdown
            }
        case .suggesting(let found):
            VStack(alignment: .leading, spacing: 10) {
                Text(dictation.adds(found) ? "Add “\(found.word)” to the dictionary?" : "Record “\(found.word)”?").font(.headline)
                Text("You changed “\(found.heard)” to “\(found.word)”. Record it, and dictation knows the word by its sound.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Ignore") { dictation.ignore(found) }
                    Spacer()
                    if dictation.adds(found) { Button("Add") { dictation.learn(found, recording: false) } }
                    Button("Record It") { dictation.learn(found, recording: true) }
                        .buttonStyle(.borderedProminent)
                }
                countdown
            }
        case .recording:
            HStack {
                WordRecording(recorder: dictation.recorder)
                Spacer()
                Button("Cancel") { dictation.cancel() }
            }
        case .failed(let message):
            HStack {
                Label(message, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                Spacer()
                Button("Close") { dictation.cancel() }
            }
        }
    }

    /// The time left to answer.
    private var countdown: some View {
        TimelineView(.animation) { context in
            let left = max(0, dictation.deadline.timeIntervalSince(context.date)) / Dictation.copyTime
            Capsule().fill(Color.accentColor)
                .scaleEffect(x: left, anchor: .leading)
                .frame(height: 3)
        }
    }

    private var live: some View {
        HStack(alignment: .bottom, spacing: 12) {
            // The agent's face, and below it the voice, level with the last line.
            VStack(spacing: 7) {
                AgentFace(agent: dictation.agent, size: 24)
                Group {
                    if dictation.phase == .listening {
                        VoiceBars(level: dictation.level)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .frame(width: 26, height: 15)
            }
            // Always three lines tall. A new line moves the text up.
            Text("\n\n").font(.callout).hidden()
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { box = $0 }
                .overlay(alignment: .topLeading) {
                    Text(dictation.heard.isEmpty ? (dictation.phase == .listening ? "Listening" : "Writing") : dictation.heard)
                        .font(.callout)
                        .foregroundStyle(dictation.heard.isEmpty ? .secondary : .primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        // Changed words replace the old ones at once: a fade looks like a flicker.
                        .contentTransition(.identity)
                        .transaction { $0.animation = nil }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
                        .offset(y: min(0, box - height))
                        .animation(.easeOut(duration: 0.18), value: height)
                }
                .clipped()
        }
    }
}

/// Bars that move with the voice.
struct VoiceBars: View {
    let level: Float

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array([0.5, 0.85, 1, 0.7, 0.45].enumerated()), id: \.offset) { _, weight in
                Capsule().fill(Color.accentColor)
                    .frame(width: 3, height: 3 + 12 * CGFloat(level) * weight)
            }
        }
        .animation(.easeOut(duration: 0.1), value: level)
    }
}

/// What to say while a word of the dictionary is recorded, and how often it was heard.
struct WordRecording: View {
    let recorder: WordRecorder

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch recorder.step {
            case .off: Text("Not recording").font(.headline)
            case .starting: Text("Getting ready…").font(.headline)
            case .recording, .checking: Text("Say “\(recorder.word)”, then pause").font(.headline)
            }
            HStack(spacing: 8) {
                ForEach(0..<WordRecorder.needed, id: \.self) { index in
                    Image(systemName: index < recorder.takes.sounds.count ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(index < recorder.takes.sounds.count ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                }
                .font(.title2)
                VoiceBars(level: recorder.level).frame(width: 26, height: 15)
            }
            .accessibilityElement()
            .accessibilityLabel("\(recorder.takes.sounds.count) of \(WordRecorder.needed) recorded")
            if let problem = recorder.problem { Text(problem).font(.callout).foregroundStyle(.secondary) }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
