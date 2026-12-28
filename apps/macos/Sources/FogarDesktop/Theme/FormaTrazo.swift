import SwiftUI

/// One of the prototype's line drawings, from its own SVG path, scaled to
/// the height it gets and centred. What the path draws past its box runs on to the sides, so cells
/// side by side share one line.
nonisolated struct FormaTrazo: Shape {
    let d: String
    let caja: CGRect

    func path(in rect: CGRect) -> Path {
        let e = rect.height / caja.height
        return Trazo.leer(d).applying(CGAffineTransform(translationX: rect.midX - caja.midX * e, y: rect.minY - caja.minY * e).scaledBy(x: e, y: e))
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
