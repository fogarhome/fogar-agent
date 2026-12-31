import AppKit
import Observation

/// What the person does to the file they look at, whatever draws it.
protocol Lienzo: AnyObject {
    func tamano(_ t: MandoArchivo.Tamano)
    /// Ignoring case and accents. Empty: the marks go.
    func buscar(_ q: String)
    /// To the result after this one, or before it.
    func resultado(_ paso: Int)
    func enfocar()
}

/// The page, the size and the search of an open file: the buttons, the menus and the keys act here,
/// and the canvas says how it stands. It never holds what the file says.
@Observable
final class MandoArchivo {
    /// `ancho`: as wide as its room, to read a long image.
    enum Tamano { case mas, menos, ajustado, ancho }

    struct Busqueda: Equatable {
        var texto = ""
        var total = 0
        /// The one on show, from 1; 0, none.
        var actual = 0
        /// Still going through the file.
        var sigue = false
    }

    /// As it is seen: 1, its own size.
    var escala: CGFloat = 1
    /// Larger than its room: the arrows move over it.
    var ampliado = false
    /// Whole, a long image is a thin strip.
    var estrecha = false
    var pagina = 1
    var paginas = 0
    private(set) var busqueda: Busqueda?
    /// Bumped to put the cursor in the search field, open already or not.
    private(set) var pideBuscar = 0
    /// Held while its file is open: another section takes it off the screen, and it comes back as it was.
    @ObservationIgnored var lienzo: (any Lienzo)?

    /// A short word finds everything: with one letter nothing is looked for.
    static let minimo = 2

    func vaciar() {
        lienzo = nil
        (escala, ampliado, estrecha, pagina, paginas, busqueda) = (1, false, false, 1, 0, nil)
    }

    func empezarBusqueda() {
        if busqueda == nil { busqueda = Busqueda() }
        pideBuscar += 1
    }

    func buscar(_ q: String) {
        guard busqueda != nil, q != busqueda?.texto else { return }
        busqueda = Busqueda(texto: q)
        let limpio = q.trimmingCharacters(in: .whitespacesAndNewlines)
        lienzo?.buscar(limpio.count < Self.minimo ? "" : limpio)
    }

    func dejarDeBuscar() {
        guard busqueda != nil else { return }
        busqueda = nil
        lienzo?.buscar("")
    }

    func resultado(_ paso: Int) { if busqueda?.total ?? 0 > 0 { lienzo?.resultado(paso) } }

    /// From the canvas.
    func hallado(total: Int, actual: Int, sigue: Bool = false) {
        guard busqueda != nil else { return }
        busqueda?.total = total
        busqueda?.actual = actual
        busqueda?.sigue = sigue
    }
}

/// How the chat, its list and an open document share the window.
nonisolated struct RepartoVisor: Equatable {
    static let lista: CGFloat = 261
    static let panelMin: CGFloat = 420
    static let chatMin: CGFloat = 400

    /// The list does not fit beside the document.
    let sinSitio: Bool
    let panel: CGFloat
    let chat: CGFloat
    /// The room of chat and document together.
    var libre: CGFloat { panel + chat }

    /// `ancho`: all of them together; `mitad`: the document's part of what the list leaves.
    init(ancho: CGFloat, columna: Bool, mitad: Double, leyendo: Bool) {
        guard leyendo else {
            (sinSitio, panel, chat) = (false, 0, max(0, ancho - (columna ? Self.lista : 0)))
            return
        }
        sinSitio = ancho - Self.lista < Self.panelMin + Self.chatMin
        let libre = max(0, ancho - (columna && !sinSitio ? Self.lista : 0))
        // Narrower than both (the first pass of a window): the chat gives way.
        panel = min(max(min((libre * mitad).rounded(), libre - Self.chatMin), Self.panelMin), libre)
        chat = libre - panel
    }

    /// The part a document of this width takes.
    func mitad(panel: CGFloat) -> Double {
        libre > 0 ? min(max(panel, Self.panelMin), max(Self.panelMin, libre - Self.chatMin)) / libre : 0.5
    }
}
