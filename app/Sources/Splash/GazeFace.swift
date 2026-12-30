import SwiftUI

/// The parts of a face the user picked; nil parts come from the agent's name.
struct AgentLook: Codable, Equatable, Hashable, Sendable {
    var color: String?
    var shape: String?
    var eyes: String?

    static let splash = AgentLook(color: "#f9b4d8", shape: "square", eyes: "shine")
}

/// DiceBear's "Gaze 3D" (https://www.dicebear.com/styles/gaze-3d/, CC0 1.0): a face put together from a seed
/// and a look, with the style's own animations.
@MainActor
struct GazeFace {
    private struct Keyframe {
        let at: Double
        let value: Double
        let easing: Easing?
    }

    private enum Easing {
        case hold
        case bezier(Double, Double, Double, Double)

        init?(_ value: Any?) {
            if let name = value as? String {
                switch name {
                case "hold": self = .hold
                case "easeInOut": self = .bezier(0.42, 0, 0.58, 1)
                default: return nil
                }
            } else if let curve = value as? [String: NSNumber], let x1 = curve["x1"], let y1 = curve["y1"],
                      let x2 = curve["x2"], let y2 = curve["y2"] {
                self = .bezier(x1.doubleValue, y1.doubleValue, x2.doubleValue, y2.doubleValue)
            } else {
                return nil
            }
        }

        func apply(_ x: Double) -> Double {
            guard case .bezier(let x1, let y1, let x2, let y2) = self else { return 0 }
            func point(_ t: Double, _ a: Double, _ b: Double) -> Double {
                3 * (1 - t) * (1 - t) * t * a + 3 * (1 - t) * t * t * b + t * t * t
            }
            var low = 0.0, high = 1.0
            for _ in 0..<20 {
                let middle = (low + high) / 2
                if point(middle, x1, x2) < x { low = middle } else { high = middle }
            }
            return point(low, y1, y2)
        }
    }

    private struct Motion {
        let duration: Double
        let origin: CGPoint?
        let tracks: [String: [Keyframe]]

        func value(_ track: String, at time: Double, else base: Double) -> Double {
            guard let frames = tracks[track] else { return base }
            let phase = time.truncatingRemainder(dividingBy: duration) / duration * 100
            var from = Keyframe(at: 0, value: base, easing: nil), to = Keyframe(at: 100, value: base, easing: nil)
            for frame in frames {
                if frame.at <= phase { from = frame } else { to = frame; break }
            }
            let part = (phase - from.at) / max(to.at - from.at, 0.0001)
            return from.value + (to.value - from.value) * (from.easing?.apply(part) ?? part)
        }
    }

    private indirect enum Node {
        case group(CGAffineTransform, opacity: Double, [Motion], box: CGRect, [Node])
        case image(NSImage, CGRect)

        var box: CGRect {
            switch self {
            case .group(let transform, _, _, let box, _): box.applying(transform)
            case .image(_, let rect): rect
            }
        }
    }

    private var root: [Node] = []

    static func variants(of component: String, in definition: [String: Any]) -> [String] {
        let components = definition["components"] as? [String: [String: Any]]
        return (components?[component]?["variants"] as? [String: Any] ?? [:]).keys.sorted()
    }

    static func colors(in definition: [String: Any]) -> [String] {
        let body = (definition["colors"] as? [String: [String: Any]])?["body"]
        return ["#f9b4d8"] + (body?["values"] as? [String] ?? [])
    }

    init(seed: String, look: AgentLook, definition: [String: Any]) {
        let components = definition["components"] as? [String: [String: Any]] ?? [:]
        func random(_ key: String) -> Double {
            // FNV-1a over the UTF-16 units, then Mulberry32, as @dicebear/core does.
            var t = "\(seed):\(key)".utf16.reduce(UInt32(0x811c9dc5)) { ($0 ^ UInt32($1)) &* 0x01000193 } &+ 0x6d2b79f5
            t = (t ^ (t >> 15)) &* (t | 1)
            t ^= t &+ ((t ^ (t >> 7)) &* (t | 61))
            return Double(t ^ (t >> 14)) / 4_294_967_296
        }

        var variants: [String: String] = [:]
        var transforms: [String: CGAffineTransform] = [:]
        for (name, component) in components {
            let names = Self.variants(of: name, in: definition)
            guard !names.isEmpty else { continue }
            let picked = name == "shape" ? look.shape : name == "eyes" ? look.eyes : nil
            variants[name] = picked.flatMap { names.contains($0) ? $0 : nil } ?? names[Int(random("\(name)Variant") * Double(names.count))]

            func ranged(_ key: String, else base: Double) -> Double {
                guard let range = component[key.lowercased()] as? [String: NSNumber], let low = range["min"]?.doubleValue,
                      let high = range["max"]?.doubleValue else { return base }
                return low + random("\(name)\(key)") * (high - low)
            }
            let middle = CGPoint(x: ((component["width"] as? NSNumber)?.doubleValue ?? 0) / 2,
                                 y: ((component["height"] as? NSNumber)?.doubleValue ?? 0) / 2)
            let scale = ranged("Scale", else: 1)
            transforms[name] = CGAffineTransform(translationX: -middle.x, y: -middle.y)
                .concatenating(.init(scaleX: scale, y: scale))
                .concatenating(.init(rotationAngle: ranged("Rotate", else: 0) * .pi / 180))
                .concatenating(.init(translationX: middle.x, y: middle.y))
        }

        let lists = definition["colors"] as? [String: [String: Any]] ?? [:]
        var colors: [String: String] = [:]
        let bodies = (lists["body"]?["values"] as? [String] ?? []).sorted()
        colors["body"] = look.color ?? (bodies.isEmpty ? "#9cc8fb" : bodies[Int(random("bodyColor") * Double(bodies.count))])
        for name in ["ink", "side", "glint"] {
            guard let other = lists[name]?["contrastTo"] as? String, let against = colors[other] else { continue }
            let values = lists[name]?["values"] as? [String] ?? []
            colors[name] = values.max { abs(Self.light($0) - Self.light(against)) < abs(Self.light($1) - Self.light(against)) }
        }

        func text(_ value: Any) -> String {
            (value as? [String: Any]).flatMap { colors[$0["name"] as? String ?? ""] } ?? "\(value)"
        }

        /// The shapes of a component as one picture, painted as the groups around it say.
        func picture(_ elements: [[String: Any]], paint: [String: String], box: CGRect) -> Node? {
            func written(_ attributes: [String: Any]) -> String {
                attributes.keys.sorted().map { " \($0)=\"\(text(attributes[$0]!))\"" }.joined()
            }
            func emit(_ element: [String: Any]) -> String {
                let name = element["name"] as? String ?? "g"
                let inside = (element["children"] as? [[String: Any]] ?? []).map(emit).joined()
                return "<\(name)\(written(element["attributes"] as? [String: Any] ?? [:]))>\(inside)</\(name)>"
            }
            let svg = #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="\#(box.minX) \#(box.minY) \#(box.width) \#(box.height)" "#
                + #"width="192" height="192" fill="none"><g\#(written(paint))>\#(elements.map(emit).joined())</g></svg>"#
            return Self.image(svg).map { .image($0, box) }
        }

        func node(_ element: [String: Any], paint: [String: String]) -> Node? {
            guard let name = element["name"] as? String else { return nil }
            let attributes = element["attributes"] as? [String: Any] ?? [:]
            var paint = paint
            for key in ["fill", "stroke"] { if let value = attributes[key] { paint[key] = text(value) } }
            var transform = Self.matrix(attributes["transform"] as? String)
            var children: [Node] = []
            if element["type"] as? String == "component" {
                guard let variant = variants[name],
                      let picked = (components[name]?["variants"] as? [String: [String: Any]])?[variant] else { return nil }
                let elements = picked["elements"] as? [[String: Any]] ?? []
                transform = (transforms[name] ?? .identity).concatenating(transform)
                switch name {
                case "shape":
                    children = [picture(elements, paint: paint, box: CGRect(x: 0, y: 0, width: 100, height: 100))].compactMap { $0 }
                case "eyes":
                    // The eyes keep their blink, a motion of the group around their shapes.
                    children = elements.compactMap { blinking($0, paint: paint) }
                default:
                    children = elements.compactMap { node($0, paint: paint) }
                }
            } else {
                children = (element["children"] as? [[String: Any]] ?? []).compactMap { node($0, paint: paint) }
            }
            return group(element, transform: transform, children: children)
        }

        func blinking(_ element: [String: Any], paint: [String: String]) -> Node? {
            let shapes = element["children"] as? [[String: Any]] ?? []
            let children = [picture(shapes, paint: paint, box: CGRect(x: -4, y: -4, width: 24, height: 24))].compactMap { $0 }
            return group(element, transform: .identity, children: children)
        }

        func group(_ element: [String: Any], transform: CGAffineTransform, children: [Node]) -> Node? {
            guard let first = children.first else { return nil }
            let attributes = element["attributes"] as? [String: Any] ?? [:]
            let opacity = Double(attributes["opacity"] as? String ?? "") ?? 1
            let motions = (element["animations"] as? [[String: Any]] ?? []).map { animation in
                let origin = animation["origin"] as? [String: NSNumber]
                let usual = animation["easing"]
                return Motion(
                    duration: (animation["duration"] as? NSNumber)?.doubleValue ?? 1,
                    origin: origin.map { CGPoint(x: $0["x"]?.doubleValue ?? 0, y: $0["y"]?.doubleValue ?? 0) },
                    tracks: (animation["tracks"] as? [String: [String: Any]] ?? [:]).mapValues { track in
                        (track["keyframes"] as? [[String: Any]] ?? []).map {
                            Keyframe(at: ($0["at"] as? NSNumber)?.doubleValue ?? 0, value: ($0["value"] as? NSNumber)?.doubleValue ?? 0,
                                     easing: Easing($0["easing"] ?? usual))
                        }
                    })
            }
            let box = children.dropFirst().reduce(first.box) { $0.union($1.box) }
            return .group(transform, opacity: opacity, motions, box: box, children)
        }

        let canvas = (definition["canvas"] as? [String: Any])?["elements"] as? [[String: Any]] ?? []
        root = canvas.compactMap { node($0, paint: [:]) }
    }

    /// Draws the face at `time` into a square of `size`; time 0 is its pose at rest.
    func draw(in context: GraphicsContext, size: CGFloat, time: Double) {
        var context = context
        context.scaleBy(x: size / 100, y: size / 100)
        // The style leaves room around its shapes: a little larger still keeps the hop inside.
        context.translateBy(x: 50, y: 50)
        context.scaleBy(x: 1.2, y: 1.2)
        context.translateBy(x: -50, y: -50)
        for node in root { draw(node, in: context, time: time) }
    }

    private func draw(_ node: Node, in context: GraphicsContext, time: Double) {
        switch node {
        case .image(let image, let rect):
            context.draw(Image(nsImage: image), in: rect)
        case .group(var transform, var opacity, let motions, let box, let children):
            for motion in motions {
                let bounds = box.applying(transform)
                let origin = motion.origin ?? CGPoint(x: bounds.midX, y: bounds.midY)
                transform = transform
                    .concatenating(.init(translationX: -origin.x, y: -origin.y))
                    .concatenating(.init(scaleX: motion.value("scaleX", at: time, else: 1), y: motion.value("scaleY", at: time, else: 1)))
                    .concatenating(.init(translationX: origin.x + motion.value("translateX", at: time, else: 0),
                                         y: origin.y + motion.value("translateY", at: time, else: 0)))
                opacity = motion.value("opacity", at: time, else: opacity)
            }
            guard opacity > 0 else { return }
            var context = context
            context.concatenate(transform)
            context.opacity *= opacity
            for child in children { draw(child, in: context, time: time) }
        }
    }

    private static var images: [String: NSImage] = [:]

    private static func image(_ svg: String) -> NSImage? {
        if let image = images[svg] { return image }
        images[svg] = NSImage(data: Data(svg.utf8))
        return images[svg]
    }

    /// `matrix(a b c d e f)`, the one transform the style writes.
    private static func matrix(_ text: String?) -> CGAffineTransform {
        let n = (text ?? "").split { "matrix(), ".contains($0) }.compactMap { Double($0) }
        return n.count == 6 ? CGAffineTransform(a: n[0], b: n[1], c: n[2], d: n[3], tx: n[4], ty: n[5]) : .identity
    }

    private static func light(_ hex: String) -> Double {
        let value = Int(hex.dropFirst(), radix: 16) ?? 0
        return 0.2126 * Double(value >> 16 & 255) + 0.7152 * Double(value >> 8 & 255) + 0.0722 * Double(value & 255)
    }
}
