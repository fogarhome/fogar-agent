import AppKit
import FogarWire
import PDFKit
import SwiftUI
import Testing
@testable import FogarDesktop

// The document beside the chat, with the app's own views in a window off the screen: how the room
// is shared, that what was pressed stays where it was, and what the canvases do with a file.

@Suite struct RepartoDelAncho {
    @Test func cadaVentana() {
        // 940, 1100 and 1600 wide, less the strip.
        let min = RepartoVisor(ancho: 863, columna: true, mitad: 0.5, leyendo: true)
        #expect(min.sinSitio && min.panel == 432 && min.chat == 431)
        let normal = RepartoVisor(ancho: 1023, columna: true, mitad: 0.5, leyendo: true)
        #expect(normal.sinSitio && normal.panel == 512 && normal.chat == 511)
        let grande = RepartoVisor(ancho: 1523, columna: true, mitad: 0.5, leyendo: true)
        #expect(!grande.sinSitio && grande.panel == 631 && grande.chat == 631)
        #expect(RepartoVisor(ancho: 1081, columna: true, mitad: 0.5, leyendo: true).sinSitio == false, "420 + 400 + the list")
        #expect(RepartoVisor(ancho: 1080, columna: true, mitad: 0.5, leyendo: true).sinSitio)
        // Closed, only the list counts.
        #expect(RepartoVisor(ancho: 863, columna: true, mitad: 0.9, leyendo: false).chat == 602)
        #expect(RepartoVisor(ancho: 863, columna: false, mitad: 0.9, leyendo: false).chat == 863)
    }

    @Test(arguments: [0.0, 0.1, 0.5, 0.9, 1.0]) func losMinimosSeRespetan(mitad: Double) {
        for ancho in stride(from: CGFloat(820), through: 2000, by: 59) {
            for columna in [true, false] {
                let r = RepartoVisor(ancho: ancho, columna: columna, mitad: mitad, leyendo: true)
                #expect(r.panel >= RepartoVisor.panelMin && r.chat >= RepartoVisor.chatMin, "\(ancho) \(mitad)")
                #expect(r.panel + r.chat + (columna && !r.sinSitio ? RepartoVisor.lista : 0) == ancho)
            }
        }
        #expect(RepartoVisor(ancho: 0, columna: true, mitad: mitad, leyendo: true).chat == 0)
    }

    /// Dragged past an end, it stops there, and what is kept is what is seen.
    @Test func arrastrarSePara() {
        let r = RepartoVisor(ancho: 1200, columna: false, mitad: 0.5, leyendo: true)
        func tras(_ w: CGFloat) -> CGFloat { RepartoVisor(ancho: 1200, columna: false, mitad: r.mitad(panel: w), leyendo: true).panel }
        #expect(tras(500) == 500 && tras(10) == 420 && tras(5000) == 800)
    }

    /// The list that goes for a document is not a preference; ⌃⌘S brings it over the chat.
    @Test func laListaSeEscondeSinGuardarse() {
        let d = UserDefaults.standard, antes = ["columnaChats", "anchoVisor", "seccion"].map { ($0, d.object(forKey: $0)) }
        defer { for (k, v) in antes { d.set(v, forKey: k) } }
        d.removeObject(forKey: "anchoVisor")
        let nav = Navegacion()
        nav.saltar(.init(seccion: .conversacion, apartado: nil, luego: {}))
        nav.columna = true
        #expect(nav.mitad == 0.5)
        nav.sinSitio = true
        #expect(!nav.lista && nav.columna)
        nav.alternarLista()
        #expect(nav.lista && nav.listaEncima && d.bool(forKey: "columnaChats"))
        nav.alternarLista()
        #expect(!nav.lista && d.bool(forKey: "columnaChats"))
        // Another section has its own, whatever is open in Chats.
        nav.saltar(.init(seccion: .casa, apartado: nil, luego: {}))
        #expect(nav.lista)
        nav.saltar(.init(seccion: .conversacion, apartado: nil, luego: {}))
        nav.alternarLista()
        nav.sinSitio = false
        #expect(nav.lista && !nav.listaEncima)
        nav.alternarLista()
        #expect(!nav.lista && !d.bool(forKey: "columnaChats"))
        nav.mitad = 0.6
        #expect(Navegacion().mitad == 0.6)
    }
}

#if DEBUG
@Suite(.serialized, .sinCompetir) struct PanelEnElChat {
    typealias Escena = RepintadoPorToken

    static let adjuntos = [
        WireAttachment(index: 0, name: "comparativa-de-los-presupuestos-del-bano-definitiva.pdf", mime: "application/pdf", size: 214_000, width: nil, height: nil),
        WireAttachment(index: 1, name: "partidas.csv", mime: "text/csv", size: 900, width: nil, height: nil),
    ]
    static let conArchivos = WireMessage(id: "mf", text: "Te paso los papeles de la reforma, a ver qué te parecen los dos presupuestos.", mine: true, from_name: nil,
                                         state: .past, error_code: nil, history_id: "hf", attachments: adjuntos)

    /// A long chat with the files `antes` rows over its end.
    static func charla(tras n: Int) -> WireConversation {
        let largo = (0..<12).flatMap { i -> [WireEntry] in
            [.message(mensaje("Pregunta \(i), con algo más de texto para que se parta en varias líneas cuando el chat se estrecha")),
             .turn(Escena.turnoDe("t\(i)", reply: String(repeating: "Una respuesta que ocupa lo suyo y se parte. ", count: 6), acabado: true, pasos: []))]
        }
        return vista(entradas: largo + [.message(conArchivos)] + largo.prefix(n))
    }

    static func texto(_ id: String, _ t: String = "hola") -> ArchivoVisible {
        ArchivoVisible(id: id, nombre: "a.txt", mime: "text/plain", bytes: t.utf8.count, local: true) { _ in Data(t.utf8) }
    }

    static func hijas<V: NSView>(_ v: NSView?, _ t: V.Type) -> [V] {
        guard let v else { return [] }
        return (v as? V).map { [$0] } ?? v.subviews.flatMap { hijas($0, t) }
    }

    private func montar(_ tamano: CGSize, tras n: Int) async throws -> CuerposPorPantalla.Banco {
        let b = try await CuerposPorPantalla.Banco(.chat, tamano: tamano)
        b.nav.mitad = 0.5
        b.link.recibir(.conversation(Self.charla(tras: n)))
        await b.pintar(.milliseconds(500))
        return b
    }

    /// The file's row, in points from the top of the window.
    private func alto(_ b: CuerposPorPantalla.Banco, _ id: String) -> CGFloat? {
        Self.hijas(b.ventana.contentView, SitioHilo.Ancla.Vista.self).first { $0.id == id && !$0.visibleRect.isEmpty }.map { b.ventana.contentView!.bounds.height - $0.convert($0.bounds, to: nil).maxY }
    }

    /// The row pressed does not move on screen when the chat narrows, nor when it widens again.
    @Test(arguments: [0, 1, 2]) func loPulsadoNoSeMueve(tras n: Int) async throws {
        let b = try await montar(CGSize(width: 863, height: 620), tras: n)
        defer { b.nav.mitad = 0.5; b.cerrar() }
        let id = b.conv.clave(Self.adjuntos[1], de: Self.conArchivos)
        let antes = try #require(alto(b, id))
        b.conv.visor.abrir([Self.texto(id)], en: 0)
        await b.pintar(.milliseconds(900))
        #expect(b.nav.sinSitio && b.conv.visor.puedeGuardar)
        let abierto = try #require(alto(b, id))
        #expect(abs(abierto - antes) < 1.5, "\(antes) → \(abierto)")
        b.conv.visor.quitar()
        await b.pintar(.milliseconds(900))
        let despues = try #require(alto(b, id))
        #expect(abs(despues - antes) < 1.5, "\(antes) → \(abierto) → \(despues)")
        #expect(!b.nav.sinSitio)
        // And at the end again, what comes is followed.
        if n == 0 {
            let scroll = try #require(Self.hijas(b.ventana.contentView, SitioHilo.Sonda.Vista.self).first?.enclosingScrollView)
            #expect(abs(scroll.documentView!.frame.height - scroll.contentView.bounds.maxY) < 24)
        }
    }

    /// The canvases in the window: they take the keyboard, and closed there is nothing left.
    @Test func elTecladoVaYVuelve() async throws {
        let b = try await montar(CGSize(width: 863, height: 620), tras: 0)
        defer { b.cerrar() }
        let id = b.conv.clave(Self.adjuntos[0], de: Self.conArchivos)
        b.conv.visor.abrir([Self.texto(id, "Una lámpara, otra LAMPARA y la lampara de la dirección https://fogar.example")], en: 0)
        await b.pintar(.milliseconds(500))
        let campo = try #require(Self.hijas(b.ventana.contentView, LienzoTexto.Vista.self).first?.campo)
        #expect(b.ventana.firstResponder === campo && b.conv.visor.conFoco)
        #expect(!campo.isEditable && campo.textStorage?.attribute(.link, at: 60, effectiveRange: nil) == nil)
        let m = b.conv.visor.mando
        m.empezarBusqueda()
        m.buscar("lampara")
        #expect(m.busqueda?.total == 3 && m.busqueda?.actual == 1)
        m.resultado(-1)
        #expect(m.busqueda?.actual == 3)
        m.buscar("x")
        #expect(m.busqueda?.total == 0)
        m.dejarDeBuscar()
        weak let lienzo = campo.enclosingScrollView
        b.conv.visor.quitar()
        await b.pintar(.milliseconds(800))
        #expect(Self.hijas(b.ventana.contentView, LienzoTexto.Vista.self).isEmpty)
        #expect(!b.conv.visor.conFoco)
        _ = lienzo
    }

    /// Nothing in a PDF is followed, and it is searched without accents.
    @Test func elPdfSeBuscaYNoLlevaAningunSitio() async throws {
        let b = try await montar(CGSize(width: 863, height: 620), tras: 0)
        defer { b.cerrar() }
        let datos = NSMutableData()
        let c = try #require(CGContext(consumer: CGDataConsumer(data: datos)!, mediaBox: nil, nil))
        for n in 1...3 {
            c.beginPDFPage(nil)
            c.textPosition = CGPoint(x: 72, y: 650)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "Página \(n) de https://fogar.example", attributes: [.font: NSFont.systemFont(ofSize: 24)])), c)
            c.endPDFPage()
        }
        c.closePDF()
        let d = datos as Data
        b.conv.visor.abrir([ArchivoVisible(id: "p", nombre: "p.pdf", mime: "application/pdf", bytes: d.count, local: true) { _ in d }], en: 0)
        #expect(await esperar { b.conv.visor.puedeGuardar })
        await b.pintar(.milliseconds(500))
        let v = try #require(Self.hijas(b.ventana.contentView, LienzoPDF.Vista.self).first)
        #expect(!v.enableDataDetectors && v.delegate != nil)
        v.delegate?.pdfViewWillClick?(onLink: v, with: URL(string: "https://fogar.example")!) // answered here: nothing opens
        let m = b.conv.visor.mandoDocumento
        #expect(m.paginas == 3 && m.pagina == 1 && m.escala > 0.3 && m.escala < 1)
        let e = m.escala
        m.lienzo?.tamano(.mas)
        #expect(abs(m.escala - e * 1.25) < 0.01)
        m.empezarBusqueda()
        m.buscar("pagina")
        #expect(await esperar { m.busqueda?.sigue == false })
        #expect(m.busqueda?.total == 3 && m.busqueda?.actual == 1)
        m.resultado(1); m.resultado(1)
        #expect(await esperar { m.pagina == 3 })
        // An image over it does not touch it.
        let foto = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 30, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                 isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?.representation(using: .png, properties: [:]))
        b.conv.visor.abrir([ArchivoVisible(id: "f", nombre: "f.png", mime: "image/png", bytes: foto.count, local: true) { _ in foto }], en: 0)
        await b.pintar(.milliseconds(300))
        b.conv.visor.quitar()
        await b.pintar(.milliseconds(300))
        #expect((b.ventana.firstResponder as? NSView)?.isDescendant(of: v) == true, "the keyboard is in the document again")
        #expect(Self.hijas(b.ventana.contentView, LienzoPDF.Vista.self).first === v && m.pagina == 3 && abs(m.escala - e * 1.25) < 0.01)
        weak var doc = v.document
        b.conv.visor.quitar()
        await b.pintar(.milliseconds(800))
        #expect(v.document == nil)
        #expect(await esperar { doc == nil })
    }

    /// The window is held only while the pointer is on the edge: the system would drag it from the top band.
    @Test func elBordeSueltaLaVentana() throws {
        let w = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 300, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        defer { w.close() }
        let asa = Asa.Vista(frame: CGRect(x: 100, y: 0, width: 9, height: 300))
        var pedido: [CGFloat?] = []
        (asa.ancho, asa.maximo, asa.poner) = (500, 700, { pedido.append($0) })
        w.contentView?.addSubview(asa)
        let e = try #require(NSEvent.enterExitEvent(with: .mouseEntered, location: CGPoint(x: 104, y: 100), modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                    context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))
        func tecla(_ c: UInt16) throws -> NSEvent {
            try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber, context: nil,
                                          characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: c))
        }
        #expect(w.isMovable)
        asa.mouseEntered(with: e)
        #expect(!w.isMovable)
        asa.mouseExited(with: e)
        #expect(w.isMovable)
        asa.mouseEntered(with: e)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: w)
        #expect(w.isMovable, "another window came in front")
        asa.mouseEntered(with: e)
        asa.removeFromSuperview()
        #expect(w.isMovable, "closed with the pointer on it")
        try asa.keyDown(with: tecla(123))
        try asa.keyDown(with: tecla(124))
        #expect(pedido == [524, 476])
    }

    /// Larger than the window: whole when it opens, whatever the window does, until it is enlarged.
    @Test func laImagenSeVeEntera() async throws {
        let b = try await CuerposPorPantalla.Banco(.chat, tamano: CGSize(width: 940, height: 620), entera: true)
        defer { b.cerrar() }
        let foto = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1600, pixelsHigh: 900, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                                 isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)?.representation(using: .png, properties: [:]))
        b.conv.visor.abrir([ArchivoVisible(id: "f", nombre: "f.png", mime: "image/png", bytes: foto.count, local: true) { _ in foto }], en: 0)
        #expect(await esperar { b.conv.visor.puedeGuardar })
        await b.pintar(.milliseconds(500))
        let v = try #require(Self.hijas(b.ventana.contentView, LienzoImagen.Vista.self).first)
        let m = b.conv.visor.mandoImagen
        func cabe() -> Bool { abs(m.escala - min(v.bounds.width / 1600, v.bounds.height / 900)) < 0.005 && !m.ampliado }
        #expect(cabe(), "\(m.escala)")
        #expect(b.ventana.firstResponder === v.lamina && b.conv.visor.conFoco, "\(String(describing: b.ventana.firstResponder))")
        b.ventana.setContentSize(CGSize(width: 1300, height: 800))
        await b.pintar(.milliseconds(300))
        #expect(cabe(), "\(m.escala)")
        m.lienzo?.tamano(.mas)
        #expect(m.ampliado)
        let e = m.escala
        b.ventana.setContentSize(CGSize(width: 1100, height: 740))
        await b.pintar(.milliseconds(300))
        #expect(abs(m.escala - e) < 0.001 && m.ampliado, "the person's size is kept")
        m.lienzo?.tamano(.ajustado)
        #expect(cabe())
    }

    /// Half a megabyte in one line, as a JSON a program writes: it does not stop the app.
    @Test func unaLineaMuyLargaNoLaPara() async throws {
        let b = try await montar(CGSize(width: 1523, height: 900), tras: 0)
        defer { b.cerrar() }
        let t = "[" + String(repeating: #"{"dia":"lunes","kWh":4.2},"#, count: 21_000).prefix(ContenidoVisor.maxTexto - 1)
        let id = "j"
        let reloj = ContinuousClock()
        var peor = Duration.zero
        let empieza = reloj.now
        b.conv.visor.abrir([ArchivoVisible(id: id, nombre: "j.json", mime: "application/json", bytes: t.utf8.count, local: true) { _ in Data(t.utf8) }], en: 0)
        while reloj.now - empieza < .seconds(4) {
            let a = reloj.now
            await b.pintar(.milliseconds(5))
            peor = max(peor, reloj.now - a)
        }
        print("LINEA_LARGA peor=\(peor)")
        #expect(b.conv.visor.puedeGuardar && peor < .seconds(1), "\(peor)")
    }
}
#endif
