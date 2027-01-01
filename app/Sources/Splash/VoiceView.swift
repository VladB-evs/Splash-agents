import SwiftUI

/// The voice chat, in the conversation's place: a shape that moves with the voice, over both sides' words.
struct VoiceView: View {
    @Environment(AppState.self) private var state
    let voice: VoiceSession

    var body: some View {
        VStack(spacing: 20) {
            Spacer()
            Button { voice.interrupt() } label: {
                VoiceOrb(voice: voice)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop the Answer")
            Text(status)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if voice.phase == .loading {
                LoadingBar(voice: voice)
            }
            ScrollView {
                VStack(spacing: 12) {
                    Text(voice.heard)
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    Text(voice.said)
                        .font(.title2)
                }
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.bottom)
            .frame(maxHeight: 180)
            if let approval = state.hub.approval {
                ApprovalCard(approval: approval)
                    .frame(maxWidth: 560)
            }
            if !state.memoryOffers.isEmpty {
                MemoryCard()
                    .frame(maxWidth: 560)
            }
            Spacer()
            HStack(spacing: 12) {
                VoiceButtons(voice: voice)
                Button("Show Chat", systemImage: "text.bubble") { state.showsVoice = false }
                    .keyboardShortcut(.cancelAction)
                Button("End", systemImage: "xmark") { state.endVoice() }
            }
            .buttonStyle(.glass)
            .controlSize(.large)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var status: String { voice.status }
}

private extension VoiceSession {
    var answeringNow: Bool {
        switch phase {
        case .thinking, .working, .speaking: true
        default: false
        }
    }
}

extension VoiceSession {
    var status: String {
        if muted, phase == .listening { return "Muted" }
        return switch phase {
        case .loading: loading
        case .listening: note ?? "Listening"
        case .thinking, .working: activity
        case .speaking: "Speaking"
        case .failed(let reason): reason
        }
    }
}

/// How far the load is, going by the time the last one took: the models tell nothing of their own.
private struct LoadingBar: View {
    let voice: VoiceSession

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.2)) { timeline in
            let elapsed = max(0, timeline.date.timeIntervalSince(voice.loadStart))
            VStack(spacing: 8) {
                // Full only when it is done.
                ProgressView(value: min(0.95, elapsed / max(1, voice.loadTakes)))
                    .tint(.splash)
                    .animation(.linear(duration: 0.2), value: elapsed)
                Text("\(Int(elapsed)) s")
                    .monospacedDigit()
                if elapsed > max(20, voice.loadTakes * 1.5) {
                    Text("This Mac is preparing the model. The first time can take 2 to 3 minutes.")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(width: 280)
        }
    }
}

/// Three soft discs that drift around one another, and swell with the voice.
private struct VoiceOrb: View {
    let voice: VoiceSession
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        // 30 frames a second: the GPU also writes the answer.
        TimelineView(.animation(minimumInterval: 1 / 30, paused: still)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            let busy = voice.phase == .thinking || voice.phase == .working || voice.phase == .loading
            let level = CGFloat(voice.level)
            ZStack {
                ForEach(Array([Color.splash, .cyan, .purple].enumerated()), id: \.offset) { index, color in
                    let turn = time * (busy ? 3 : 0.9) + Double(index) * 2.1
                    Circle()
                        .fill(color.gradient)
                        .frame(width: 120, height: 120)
                        .offset(x: cos(turn) * (14 + level * 22), y: sin(turn) * (14 + level * 22))
                        .opacity(0.75)
                        .blur(radius: 14)
                }
            }
            .scaleEffect(1 + level * 0.5 + (busy ? 0 : sin(time * 1.6) * 0.03))
            .animation(.easeOut(duration: 0.15), value: level)
            .saturation(isFailed ? 0 : 1)
        }
        .frame(width: 240, height: 240)
        .contentShape(.circle)
    }

    private var isFailed: Bool {
        if case .failed = voice.phase { true } else { false }
    }
}

/// Mute, stop and settings, on the voice screen and on its bar.
private struct VoiceButtons: View {
    @Environment(AppState.self) private var state
    let voice: VoiceSession

    var body: some View {
        Button(voice.muted ? "Unmute" : "Mute", systemImage: voice.muted ? "mic.slash.fill" : "mic.fill") { voice.toggleMute() }
            .keyboardShortcut("m", modifiers: [.command, .shift])
            .tint(voice.muted ? .red : nil)
        if voice.answeringNow {
            Button("Stop", systemImage: "stop.fill") { voice.interrupt() }
                .keyboardShortcut(".", modifiers: .command)
        }
        Button("Voice Settings", systemImage: "slider.horizontal.3") { state.section = .voice }
            .labelStyle(.iconOnly)
            .help("Voice Settings")
    }
}

/// The voice chat while something else shows: it goes on.
struct VoiceBar: View {
    @Environment(AppState.self) private var state
    let voice: VoiceSession

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Button { state.startVoice() } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "waveform")
                            .symbolEffect(.variableColor.iterative, isActive: voice.phase == .speaking)
                            .foregroundStyle(Color.splash)
                        Text(voice.status).lineLimit(1)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .help("Open the Voice Screen")
                Spacer(minLength: 12)
                VoiceButtons(voice: voice)
                Button("End", systemImage: "xmark") { state.endVoice() }
            }
            .buttonStyle(.glass)
            if let approval = state.hub.approval, state.section != .chat {
                ApprovalCard(approval: approval)
            }
            if !state.memoryOffers.isEmpty, state.section != .chat {
                MemoryCard()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: 680)
        .frame(maxWidth: .infinity)
    }
}
