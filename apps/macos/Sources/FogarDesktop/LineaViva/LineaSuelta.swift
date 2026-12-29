import SwiftUI

/// The line on its way: a stretch of it runs over the F's arch while a chat loads. Still (whole)
/// under Reduce Motion and out of sight.
struct LineaCargando: View {
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.ventanaVisible) private var visible
    @State private var fase: CGFloat = 0

    var body: some View {
        let _ = cuerpo("LineaCargando")
        let quieta = reduce || !visible
        let largo: CGFloat = 166
        Arco()
            .stroke(Color.hueso, style: StrokeStyle(lineWidth: 2.4, lineCap: .round,
                                                    dash: quieta ? [] : [largo * 0.35, largo * 0.65], dashPhase: fase))
            .frame(width: 140, height: 26)
            .task(id: quieta) {
                fase = 0
                guard !quieta else { return }
                withAnimation(.linear(duration: 1.6).repeatForever(autoreverses: false)) { fase = -largo }
            }
            .accessibilityHidden(true)
    }

    private struct Arco: Shape {
        func path(in r: CGRect) -> Path {
            Path { p in
                p.move(to: .init(x: 1, y: 20)); p.addLine(to: .init(x: 50, y: 20))
                p.addCurve(to: .init(x: 64, y: 2), control1: .init(x: 62, y: 20), control2: .init(x: 74, y: 2))
                p.addCurve(to: .init(x: 78, y: 20), control1: .init(x: 54, y: 2), control2: .init(x: 66, y: 20))
                p.addLine(to: .init(x: 139, y: 20))
            }
        }
    }
}

/// A reply that was cut: the line stops, and goes on only in dashes.
struct LineaCortada: View {
    var body: some View {
        let _ = cuerpo("LineaCortada")
        Canvas { ctx, _ in
            let y: CGFloat = 7
            func recta(_ a: CGPoint, _ b: CGPoint) -> Path { Path { $0.move(to: a); $0.addLine(to: b) } }
            ctx.stroke(recta(.init(x: 1, y: y), .init(x: 50, y: y)), with: .color(.hueso), style: .init(lineWidth: 2, lineCap: .round))
            ctx.stroke(recta(.init(x: 70, y: y), .init(x: 119, y: y)), with: .color(.huesoTenue), style: .init(lineWidth: 2, lineCap: .round, dash: [4, 6]))
            for x in [54.0, 61] {
                ctx.stroke(recta(.init(x: x, y: y + 5), .init(x: x + 6, y: y - 5)), with: .color(.error), style: .init(lineWidth: 2, lineCap: .round))
            }
        }
        .frame(width: 120, height: 14)
        .accessibilityHidden(true)
    }
}
