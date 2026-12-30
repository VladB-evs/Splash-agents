import SwiftUI

/// An agent's face. It blinks, looks around and turns while its window is active.
struct AgentFace: View {
    let name: String
    let look: AgentLook
    var size: CGFloat = 40
    /// For the small pictures that pick a part.
    var still = false
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.appearsActive) private var active

    static let definition: [String: Any] = Bundle.resources
        .url(forResource: "gaze-3d", withExtension: "json", subdirectory: "Faces")
        .flatMap { try? Data(contentsOf: $0) }
        .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    private static var drawn: [String: GazeFace] = [:]

    init(agent: AgentProfile, size: CGFloat = 40) {
        name = agent.name
        look = agent.look
        self.size = size
    }

    init(name: String, look: AgentLook, size: CGFloat, still: Bool) {
        self.name = name
        self.look = look
        self.size = size
        self.still = still
    }

    private var face: GazeFace {
        let key = "\(name)\n\(look.color ?? "") \(look.shape ?? "") \(look.eyes ?? "")"
        if let face = Self.drawn[key] { return face }
        let face = GazeFace(seed: name, look: look, definition: Self.definition)
        Self.drawn[key] = face
        return face
    }

    var body: some View {
        let face = face
        let still = still || reduced || !active
        // So that the faces don't all move at once.
        let offset = Double(name.utf8.reduce(0) { $0 &+ Int($1) } % 50) / 5
        TimelineView(.animation(minimumInterval: 1 / 30, paused: still)) { context in
            let time = still ? 0 : context.date.timeIntervalSinceReferenceDate + offset
            Canvas { context, _ in
                face.draw(in: context, size: size, time: time)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The color, shape and eyes of an agent's face.
struct LookPicker: View {
    let name: String
    @Binding var look: AgentLook?
    let current: AgentLook

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                ForEach(GazeFace.colors(in: AgentFace.definition), id: \.self) { color in
                    Button { pick { $0.color = color } } label: {
                        Circle()
                            .fill(Self.color(color))
                            .frame(width: 20, height: 20)
                            .overlay { if current.color == color { Circle().strokeBorder(.primary, lineWidth: 2) } }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Color \(color)")
                    .accessibilityAddTraits(current.color == color ? .isSelected : [])
                }
            }
            parts("Shape", "shape", \.shape)
            parts("Eyes", "eyes", \.eyes)
            if look != nil {
                Button("Reset Face") { look = nil }.buttonStyle(.hover)
            }
        }
    }

    private func parts(_ title: String, _ component: String, _ part: WritableKeyPath<AgentLook, String?>) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 34), spacing: 4)], spacing: 4) {
            ForEach(GazeFace.variants(of: component, in: AgentFace.definition), id: \.self) { variant in
                var shown = current
                shown[keyPath: part] = variant
                let selected = current[keyPath: part] == variant
                return Button { pick { $0[keyPath: part] = variant } } label: {
                    AgentFace(name: name, look: shown, size: 32, still: true)
                        .padding(1)
                        .background(selected ? AnyShapeStyle(.fill.secondary) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(title): \(variant)")
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private func pick(_ change: (inout AgentLook) -> Void) {
        var picked = current
        change(&picked)
        look = picked
    }

    private static func color(_ hex: String) -> Color {
        let value = Int(hex.dropFirst(), radix: 16) ?? 0
        return Color(red: Double(value >> 16 & 255) / 255, green: Double(value >> 8 & 255) / 255, blue: Double(value & 255) / 255)
    }
}
