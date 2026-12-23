import SwiftUI

/// A small burst of confetti falling from under the card when a task finishes — the yellow dot
/// turning green was too easy to miss. Drawn in the panel's transparent canvas, never takes clicks.
struct ConfettiBurst: View {
    /// Bumped by the model on every finished task.
    let trigger: Int
    /// The card, in canvas coordinates.
    let card: CGRect

    private struct Piece {
        var x, y, vx, vy, spin, size: Double
        var color: Color
    }
    private static let colors: [Color] = [.orange, .green, .blue, .pink, .yellow, .purple]
    private static let duration = 1.6

    @State private var pieces: [Piece] = []
    @State private var start: Date?

    var body: some View {
        TimelineView(.animation(paused: start == nil)) { context in
            Canvas { ctx, _ in
                guard let start else { return }
                let t = context.date.timeIntervalSince(start)
                guard t < Self.duration else { return }
                let fade = min(1, (Self.duration - t) / 0.5)
                for p in pieces {
                    let x = p.x + p.vx * t
                    let y = p.y + p.vy * t + 0.5 * 520 * t * t  // gravity
                    var c = ctx
                    c.opacity = fade
                    c.translateBy(x: x, y: y)
                    c.rotate(by: .radians(p.spin * t))
                    c.fill(Path(CGRect(x: -p.size / 2, y: -p.size, width: p.size, height: p.size * 2)), with: .color(p.color))
                }
            }
        }
        .allowsHitTesting(false)
        .onChange(of: trigger) { _, _ in burst() }
    }

    private func burst() {
        guard card.width > 0 else { return }
        pieces = (0..<26).map { _ in
            Piece(x: .random(in: card.minX + 8...card.maxX - 8), y: card.maxY - 6,
                  vx: .random(in: -70...70), vy: .random(in: -170...(-50)),
                  spin: .random(in: -9...9), size: .random(in: 2.5...4),
                  color: Self.colors.randomElement()!)
        }
        start = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.duration + 0.1) { start = nil }
    }
}
