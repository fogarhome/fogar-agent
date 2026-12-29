import CoreGraphics
import Testing
@testable import FogarDesktop

/// The chat's line: where it goes in each state of the chat.
@Suite struct TrazoChatTests {
    private let caja = CGRect(x: 28, y: 400, width: 700, height: 54)
    private func t(_ puertas: Int = 0, rota: Bool = false, nueva: Bool = false) -> TrazoChat {
        TrazoChat(ancho: 756, caja: caja, puertas: puertas, rota: rota, nueva: nueva)
    }

    @Test func rodeaLaCajaDeParedAPared() {
        #expect(t().entera.boundingBox == CGRect(x: 0, y: 400, width: 756, height: 54))
        #expect(t().caida == nil && t().corte == nil && t().detras == nil && t().pomo == nil)
    }

    @Test func elSueloLlegaAlBordeDeLaVentana() {
        #expect(t(2, rota: true).tierra(alto: 466)?.boundingBox == CGRect(x: 0, y: 400, width: 756, height: 66))
        #expect(t(nueva: true).tierra(alto: 466) == nil)
    }

    @Test func unaPuertaPorPermisoHastaCinco() {
        #expect(abs(t(1).entera.boundingBox.minY - 306) < 0.01)
        #expect(t(1).detras == nil && t(1).pomo != nil)
        // The first one stays where it is; the others show behind, and past five no more fit.
        #expect(t(3).entera == t(1).entera)
        #expect(t(5).detras == t(64).detras && t(4).detras != t(5).detras)
    }

    @Test func sinConexionSeCorta() {
        let r = t(2, rota: true)
        #expect(r.corte != nil && r.pomo == nil && r.detras == nil)
        #expect(r.entera.boundingBox.maxX < r.caida?.boundingBox.minX ?? 0)
        #expect(r.caida?.boundingBox.maxX == 756)
    }

    @Test func enUnaNuevaCierraLaCaja() {
        let b = t(nueva: true).entera.boundingBoxOfPath
        #expect(b.minX == 0 && b.maxX == caja.maxX && b.maxY == caja.maxY && b.minY < caja.minY - 150)
    }
}
