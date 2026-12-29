import SwiftUI

/// The line's small signs, in the prototype's 16-unit box: the ember on its thread (Fogar at
/// work) and the door (it waits for a permission).
struct GlifoLinea: View {
    enum Signo { case marcha, puerta }
    let signo: Signo
    var tam: CGFloat = 16

    var body: some View {
        let _ = cuerpo("GlifoLinea")
        Canvas { ctx, size in
            ctx.scaleBy(x: size.width / 16, y: size.height / 16)
            var p = Path()
            switch signo {
            case .marcha:
                p.move(to: .init(x: 0, y: 8)); p.addLine(to: .init(x: 4.5, y: 8))
                p.move(to: .init(x: 11.5, y: 8)); p.addLine(to: .init(x: 16, y: 8))
                ctx.fill(Path(ellipseIn: .init(x: 5, y: 5, width: 6, height: 6)), with: .color(.llama))
            case .puerta:
                p.move(to: .init(x: 0, y: 13.5)); p.addLine(to: .init(x: 3.5, y: 13.5))
                p.addArc(tangent1End: .init(x: 3.5, y: 3), tangent2End: .init(x: 8, y: 3), radius: 1.5)
                p.addArc(tangent1End: .init(x: 12.5, y: 3), tangent2End: .init(x: 12.5, y: 8), radius: 1.5)
                p.addLine(to: .init(x: 12.5, y: 13.5)); p.addLine(to: .init(x: 16, y: 13.5))
                ctx.fill(Path(ellipseIn: .init(x: 8.9, y: 8.1, width: 1.6, height: 1.6)), with: .color(.hueso))
            }
            ctx.stroke(p, with: .color(signo == .marcha ? .llama : .hueso), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
        }
        .frame(width: tam, height: tam)
        .accessibilityHidden(true)
    }
}
