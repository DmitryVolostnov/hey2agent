import SwiftUI

/// A small burst of confetti falling from under the card when a task finishes — the yellow dot
/// turning green was too easy to miss. Drawn in the panel's transparent canvas, never takes clicks.
struct ConfettiBurst: View {
    /// Bumped by the model on every finished task.
    let trigger: Int
    /// The card, in canvas coordinates.
    let card: CGRect
    var style: Style = .confetti

    enum Style { case confetti, sparks }

    private struct Piece {
        var x, y, vx, vy, spin, size: Double
        var color: Color
    }
    private static let colors: [Color] = [.orange, .green, .blue, .pink, .yellow, .purple, .mint, .red]
    private static let sparkColors: [Color] = [.yellow, .orange, Color(red: 1, green: 0.95, blue: 0.6), .white]
    private var duration: Double { style == .sparks ? 1.0 : 2.0 }
    private var gravity: Double { style == .sparks ? 160 : 520 }

    @State private var pieces: [Piece] = []
    @State private var start: Date?

    var body: some View {
        TimelineView(.animation(paused: start == nil)) { context in
            Canvas { ctx, _ in
                guard let start else { return }
                let t = context.date.timeIntervalSince(start)
                guard t < duration else { return }
                let fade = min(1, (duration - t) / 0.5)
                for p in pieces {
                    let x = p.x + p.vx * t
                    let y = p.y + p.vy * t + 0.5 * gravity * t * t
                    var c = ctx
                    c.opacity = fade
                    c.translateBy(x: x, y: y)
                    if style == .sparks {
                        // A short glowing streak along the direction of flight.
                        let len = p.size * 2.5
                        let angle = atan2(p.vy + gravity * t, p.vx)
                        c.rotate(by: .radians(angle))
                        c.addFilter(.shadow(color: p.color, radius: 3))
                        c.fill(Path(roundedRect: CGRect(x: -len, y: -p.size / 4, width: len, height: p.size / 2),
                                    cornerRadius: p.size / 4), with: .color(p.color))
                    } else {
                        c.rotate(by: .radians(p.spin * t))
                        c.fill(Path(CGRect(x: -p.size / 2, y: -p.size, width: p.size, height: p.size * 2)), with: .color(p.color))
                    }
                }
            }
        }
        .allowsHitTesting(false)
        .onChange(of: trigger) { _, _ in burst() }
    }

    private func burst() {
        guard card.width > 0 else { return }
        if style == .sparks {
            // Sparks fly out of the card's lower edge, fast and short.
            pieces = (0..<30).map { _ in
                let a = Double.random(in: 0.15 * .pi...0.85 * .pi)  // downward fan
                let v = Double.random(in: 90...220)
                return Piece(x: .random(in: card.minX + 10...card.maxX - 10), y: card.maxY - 2,
                             vx: cos(a) * v * (Bool.random() ? 1 : -1), vy: sin(a) * v,
                             spin: 0, size: .random(in: 2...3.2), color: Self.sparkColors.randomElement()!)
            }
        } else {
            pieces = (0..<48).map { _ in
                Piece(x: .random(in: card.minX + 6...card.maxX - 6), y: card.maxY - 6,
                      vx: .random(in: -110...110), vy: .random(in: -260...(-80)),
                      spin: .random(in: -10...10), size: .random(in: 3.5...6),
                      color: Self.colors.randomElement()!)
            }
        }
        start = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.1) { start = nil }
    }
}
