import SwiftUI
import Testing
@testable import FogarDesktop

/// A text action's fill by state: every state looks different, and disabled never reacts.
@MainActor struct EstilosTests {
    @Test func accionTextoUnFondoPorEstado() {
        let f = { (h: Bool, p: Bool, a: Bool) in AccionTexto.fondo(hover: h, pulsado: p, activo: a, fondoEnReposo: true) }
        #expect(f(false, false, true) == .velo)
        #expect(f(true, false, true) == .veloAlto)
        #expect(f(true, true, true) == .veloPulsado)
        #expect(f(true, true, false) == .velo, "disabled: its shape, no reaction")
        #expect(AccionTexto.fondo(hover: false, pulsado: false, activo: true, fondoEnReposo: false) == .clear)
        #expect(AccionTexto.fondo(hover: true, pulsado: false, activo: true, fondoEnReposo: false) == .veloAlto)
    }
}
