import Testing
@testable import FogarDesktop

/// What choosing a row opens: a click on empty space, the open one and offline open nothing.
@MainActor struct ListaNativaTests {
    @Test func seleccionAbreSoloLoNuevo() {
        #expect(ListaConversaciones.aAbrir("c2", abierta: "c1", vivo: true) == "c2")
        #expect(ListaConversaciones.aAbrir("c2", abierta: nil, vivo: true) == "c2")
        #expect(ListaConversaciones.aAbrir(nil, abierta: "c1", vivo: true) == nil)
        #expect(ListaConversaciones.aAbrir("c1", abierta: "c1", vivo: true) == nil)
        #expect(ListaConversaciones.aAbrir("c2", abierta: "c1", vivo: false) == nil)
    }
}
