import SwiftUI

/// The room behind every section («Lumbre en la sala»): the brand's green smoke, still, brightest
/// at the top right and night at the bottom. Never animated: it costs one drawing.
struct FondoSala: View {
    var body: some View {
        let _ = cuerpo("FondoSala")
        GeometryReader { g in
            EllipticalGradient(stops: [.init(color: .salaAlta, location: 0), .init(color: .salaMedia, location: 0.45),
                                       .init(color: .salaBaja, location: 0.78), .init(color: .noche, location: 1)],
                               center: .center, startRadiusFraction: 0, endRadiusFraction: 0.5)
                .frame(width: g.size.width * 2.1, height: g.size.height * 2.1)
                .position(x: g.size.width * 0.78, y: g.size.height * -0.05)
        }
        .background(Color.noche)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
