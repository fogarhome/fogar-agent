import SwiftUI

/// One of the prototype's line drawings, from its own SVG path (absolute M L H V C Q Z), scaled to
/// the height it gets and centred. What the path draws past its box runs on to the sides, so cells
/// side by side share one line.
nonisolated struct Trazo: Shape {
    let d: String
    let caja: CGRect

    func path(in rect: CGRect) -> Path {
        let e = rect.height / caja.height
        return Self.leer(d).applying(CGAffineTransform(translationX: rect.midX - caja.midX * e, y: rect.minY - caja.minY * e).scaledBy(x: e, y: e))
    }

    static func leer(_ d: String) -> Path {
        var p = Path()
        for m in d.matches(of: /([MLHVCQZ])([^MLHVCQZ]*)/) {
            let n = m.2.split { $0 == " " || $0 == "," }.compactMap { Double($0) }
            func punto(_ i: Int) -> CGPoint { CGPoint(x: n[i], y: n[i + 1]) }
            let ahora = p.currentPoint ?? .zero
            switch (m.1, n.count) {
            case ("M", 2): p.move(to: punto(0))
            case ("L", 2): p.addLine(to: punto(0))
            case ("H", 1): p.addLine(to: CGPoint(x: n[0], y: ahora.y))
            case ("V", 1): p.addLine(to: CGPoint(x: ahora.x, y: n[0]))
            case ("Q", 4): p.addQuadCurve(to: punto(2), control: punto(0))
            case ("C", let c) where c % 6 == 0:
                for i in stride(from: 0, to: c, by: 6) { p.addCurve(to: punto(i + 4), control1: punto(i), control2: punto(i + 2)) }
            case ("Z", _): p.closeSubpath()
            default: assertionFailure("Trazo: \(m.0)")
            }
        }
        return p
    }
}

/// Cells side by side on one line, in the glass of a `Grupo`.
struct Renglon<Celdas: View>: View {
    @ViewBuilder let celdas: Celdas

    var body: some View {
        let forma = RoundedRectangle(cornerRadius: Medida.radioBloque)
        HStack(alignment: .top, spacing: 0) { celdas }
            .fixedSize(horizontal: false, vertical: true)
            .background(forma.fill(Color.vidrioFino))
            .clipShape(forma)
            .overlay(forma.strokeBorder(Color.veta, lineWidth: 1))
    }
}

/// The hairline between two cells of a `Renglon`.
struct EntreCeldas: View {
    var body: some View { Rectangle().fill(Color.veta).frame(width: 1).frame(maxHeight: .infinity) }
}
