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

    /// Three pages with a line each, at `alto` points from the foot of an A4-like page.
    static func papel(alto: CGFloat = 650) throws -> Data {
        let datos = NSMutableData()
        let c = try #require(CGContext(consumer: CGDataConsumer(data: datos)!, mediaBox: nil, nil))
        for n in 1...3 {
            c.beginPDFPage(nil)
            c.textPosition = CGPoint(x: 72, y: alto)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "Página \(n) de https://fogar.example", attributes: [.font: NSFont.systemFont(ofSize: 24)])), c)
            c.endPDFPage()
        }
        c.closePDF()
        return datos as Data
    }

    static func pdf(_ id: String, _ d: Data) -> ArchivoVisible {
        ArchivoVisible(id: id, nombre: "\(id).pdf", mime: "application/pdf", bytes: d.count, local: true) { _ in d }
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
        #expect(await esperar { m.busqueda?.total == 3 })
        #expect(m.busqueda?.actual == 1)
        m.resultado(-1)
        #expect(m.busqueda?.actual == 3)
        m.buscar("x")
        #expect(m.busqueda?.total == 0)
        m.dejarDeBuscar()
        weak var lienzo = campo.enclosingScrollView as? LienzoTexto.Vista
        #expect(lienzo != nil)
        b.conv.visor.quitar()
        await b.pintar(.milliseconds(800))
        #expect(Self.hijas(b.ventana.contentView, LienzoTexto.Vista.self).isEmpty)
        #expect(!b.conv.visor.conFoco && b.conv.visor.mandoDocumento.lienzo == nil)
        #expect(await esperar { lienzo == nil })
    }

    /// Nothing in a PDF is followed, and it is searched without accents.
    @Test func elPdfSeBuscaYNoLlevaAningunSitio() async throws {
        let b = try await montar(CGSize(width: 863, height: 620), tras: 0)
        defer { b.cerrar() }
        b.conv.visor.abrir([Self.pdf("p", try Self.papel())], en: 0)
        #expect(await esperar { b.conv.visor.puedeGuardar })
        await b.pintar(.milliseconds(500))
        let v = try #require(Self.hijas(b.ventana.contentView, LienzoPDF.Vista.self).first)
        #expect(!v.enableDataDetectors && v.delegate != nil)
        // Without an answer of ours, PDFKit opens the address itself.
        #expect((v.delegate as? NSObject)?.responds(to: #selector(PDFViewDelegate.pdfViewWillClick(onLink:with:))) == true)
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

    /// Fitted to the panel, the arrows go to the next file; larger than it, they move over it.
    @Test(arguments: [863.0, 1523]) func lasFlechasConUnPDF(ancho: Double) async throws {
        let b = try await montar(CGSize(width: ancho, height: 900), tras: 0)
        defer { b.nav.mitad = 0.5; b.cerrar() }
        let v = b.conv.visor, d = try Self.papel()
        v.abrir([Self.pdf("p", d), Self.texto("t"), Self.pdf("q", d)], en: 0)
        #expect(await esperar { v.puedeGuardar })
        await b.pintar(.milliseconds(500))
        #expect(!v.mando.ampliado, "\(v.mando.escala)")
        b.conv.aLaVista = true
        #expect(b.conv.tecla(.derecha) && v.actual?.id == "t")
        await b.pintar(.milliseconds(300))
        #expect(b.conv.tecla(.derecha) && v.actual?.id == "q")
        #expect(await esperar { v.puedeGuardar })
        await b.pintar(.milliseconds(300))
        for _ in 0..<5 { v.mando.lienzo?.tamano(.mas) }
        await b.pintar(.milliseconds(100))
        #expect(v.mando.ampliado && !b.conv.tecla(.izquierda), "\(v.mando.escala)")
        v.mando.lienzo?.tamano(.ajustado)
        #expect(!v.mando.ampliado)
        if ancho > 1500 { // the panel made wider, the same size fits
            v.mando.lienzo?.tamano(.mas)
            #expect(v.mando.ampliado)
            b.nav.mitad = 0.9
            await b.pintar(.milliseconds(500))
            #expect(!v.mando.ampliado && v.mando.escala > 1.2, "\(v.mando.escala)")
        }
        #expect(b.conv.tecla(.izquierda) && v.actual?.id == "t")
    }

    /// Another section and back: the file is where it was, as its buttons say.
    @Test func otraSeccionYVolver() async throws {
        let b = try await CuerposPorPantalla.Banco(.chat, tamano: CGSize(width: 1300, height: 760), entera: true)
        defer { b.cerrar() }
        func irYVolver() async {
            b.nav.saltar(.init(seccion: .actividad, apartado: nil, luego: {}))
            await b.pintar(.milliseconds(500))
            #expect(Self.hijas(b.ventana.contentView, LienzoPDF.Vista.self).isEmpty && Self.hijas(b.ventana.contentView, LienzoTexto.Vista.self).isEmpty)
            b.nav.saltar(.init(seccion: .conversacion, apartado: nil, luego: {}))
            await b.pintar(.milliseconds(700))
        }
        let v = b.conv.visor, m = v.mandoDocumento
        func conUnTexto(_ t: MandoArchivo.Tamano, _ e: CGFloat, csv: Bool) async throws { // apart: what it holds goes with it
            let d = Data((0..<9000).map { "Línea \($0);de un texto largo\n" }.joined().utf8)
            v.abrir([ArchivoVisible(id: "t\(csv)\(e)", nombre: "t", mime: csv ? "text/csv" : "text/plain", bytes: d.count, local: true) { _ in d }], en: 0)
            #expect(await esperar { v.puedeGuardar })
            await b.pintar(.milliseconds(500))
            m.lienzo?.tamano(t)
            func primera(_ v: LienzoTexto.Vista) -> Int { v.campo.characterIndexForInsertion(at: NSPoint(x: 20, y: v.contentView.bounds.minY + 4)) }
            let antes = try #require(Self.hijas(b.ventana.contentView, LienzoTexto.Vista.self).first)
            antes.campo.scroll(NSPoint(x: 0, y: 90_000))
            await b.pintar(.milliseconds(300)) // laid out bit by bit, its heights change under the same line
            let letra = primera(antes)
            await irYVolver()
            let vuelta = primera(antes)
            #expect(abs(vuelta - letra) < 40 && letra > 1000, "a whole line at the top: \(letra) → \(vuelta)")
            for _ in 0..<2 { await irYVolver() }
            let t = try #require(Self.hijas(b.ventana.contentView, LienzoTexto.Vista.self).first)
            #expect(abs(m.escala - e) < 0.001 && abs((t.campo.font?.pointSize ?? 0) - 14 * e) < 0.01)
            #expect(primera(t) == vuelta, "and it does not add up: \(vuelta) → \(primera(t))")
        }
        v.abrir([Self.pdf("p", try Self.papel())], en: 0)
        #expect(await esperar { v.puedeGuardar })
        await b.pintar(.milliseconds(500))
        for _ in 0..<3 { m.lienzo?.tamano(.mas) }
        m.empezarBusqueda()
        m.buscar("pagina")
        #expect(await esperar { m.busqueda?.sigue == false && m.busqueda?.total == 3 })
        m.resultado(1)
        #expect(await esperar { m.pagina == 2 })
        let e = m.escala
        await irYVolver()
        let p = try #require(Self.hijas(b.ventana.contentView, LienzoPDF.Vista.self).first)
        #expect(m.pagina == 2 && p.currentPage === p.document?.page(at: 1) && p.document != nil)
        #expect(abs(p.scaleFactor - e) < 0.001 && m.escala == p.scaleFactor)
        #expect(p.highlightedSelections?.count == 3 && m.busqueda?.actual == 2)
        m.resultado(1)
        #expect(await esperar { m.pagina == 3 } && m.busqueda?.actual == 3)

        try await conUnTexto(.mas, 1.25, csv: false)
        try await conUnTexto(.menos, 0.8, csv: false) // its lines are lower than 20 points
        try await conUnTexto(.menos, 0.8, csv: true)
        // Closed from another section, nothing is left of it.
        weak var lienzo = m.lienzo
        #expect(lienzo != nil)
        b.nav.saltar(.init(seccion: .actividad, apartado: nil, luego: {}))
        await b.pintar(.milliseconds(500))
        v.cerrar()
        #expect(m.lienzo == nil)
        #expect(await esperar { lienzo == nil })
    }

    /// The one before, on its way out, says nothing of the next one's page or size.
    @Test func elPDFQueSeVaNoEscribe() throws {
        let v = Visor(), m = v.mandoDocumento
        func uno() throws -> LienzoPDF.Vista {
            let p = LienzoPDF.Vista(v)
            p.frame = CGRect(x: 0, y: 0, width: 500, height: 500)
            p.document = PDFDocument(data: try Self.papel())
            p.empezar()
            return p
        }
        let antes = try uno(), ahora = try uno()
        defer { antes.soltar(); ahora.soltar() }
        try #require(m.lienzo === ahora && antes.currentPage != nil)
        func avisan(_ p: LienzoPDF.Vista) {
            (m.escala, m.pagina, m.ampliado) = (7, 7, true)
            for n in [Notification.Name.PDFViewScaleChanged, .PDFViewPageChanged] { NotificationCenter.default.post(name: n, object: p) }
        }
        avisan(antes)
        #expect(m.escala == 7 && m.pagina == 7 && m.ampliado)
        avisan(ahora)
        #expect(m.escala == ahora.scaleFactor && m.pagina == 1)
    }

    /// Fitted, as most are: back on its page. And closed from another section, signing out in
    /// Ajustes for one, its document goes too, although it is searching.
    @Test func elPDFCerradoDesdeOtraSeccion() async throws {
        let b = try await CuerposPorPantalla.Banco(.chat, tamano: CGSize(width: 1300, height: 760), entera: true)
        defer { b.cerrar() }
        let v = b.conv.visor, m = v.mandoDocumento
        weak var doc: PDFDocument?
        weak var lienzo: LienzoPDF.Vista?
        func conUnPDF() async throws { // apart: what it holds goes with it
            v.abrir([Self.pdf("p", try Self.papel())], en: 0)
            #expect(await esperar { v.puedeGuardar })
            await b.pintar(.milliseconds(500))
            let p = try #require(Self.hijas(b.ventana.contentView, LienzoPDF.Vista.self).first), d = try #require(p.document)
            (lienzo, doc) = (p, d)
            p.go(to: try #require(d.page(at: 1)))
            #expect(await esperar { m.pagina == 2 })
            let e = m.escala
            for s in [Seccion.actividad, .conversacion] {
                b.nav.saltar(.init(seccion: s, apartado: nil, luego: {}))
                await b.pintar(.milliseconds(700))
            }
            #expect(p.window != nil && m.pagina == 2 && p.currentPage === d.page(at: 1) && abs(p.scaleFactor - e) < 0.001 && !m.ampliado)
            m.empezarBusqueda()
            m.buscar("pagina")
        }
        try await conUnPDF()
        b.nav.saltar(.init(seccion: .actividad, apartado: nil, luego: {}))
        await b.pintar(.milliseconds(500))
        #expect(doc != nil)
        v.cerrar()
        #expect(await esperar { doc == nil && lienzo == nil })
    }

    /// Accents by the thousand on one letter take the system's search minutes: the app goes on.
    @Test func buscarNoParaLaApp() async throws {
        let b = try await montar(CGSize(width: 863, height: 620), tras: 0)
        defer { b.cerrar() }
        let v = b.conv.visor, m = v.mandoDocumento
        let malo = "aviso a" + String(repeating: "\u{301}", count: 16_000) + " final"
        v.abrir([Self.texto("m", malo)], en: 0)
        #expect(await esperar { v.puedeGuardar })
        await b.pintar(.milliseconds(500))
        m.empezarBusqueda()
        let reloj = ContinuousClock(), empieza = reloj.now
        m.buscar("nada")
        m.buscar("final")
        let parada = reloj.now - empieza
        #expect(parada < .milliseconds(100), "\(parada)")
        #expect(await esperar { m.busqueda?.sigue == false })
        #expect(m.busqueda == .init(texto: "final", total: 1, actual: 1), "the one before says nothing")
        m.buscar("nada")
        m.dejarDeBuscar()
        try await Task.sleep(for: .milliseconds(200))
        #expect(m.busqueda == nil)
    }

    /// Each row in its line, however wide: it is moved sideways, searched, enlarged and copied.
    @Test func elCSVSeVeEnColumnas() async throws {
        let b = try await montar(CGSize(width: 863, height: 620), tras: 0)
        defer { b.cerrar() }
        let v = b.conv.visor, m = v.mandoDocumento
        let d = Data(("fecha;aparato;consumo;notas\n" + (0..<4000).map { "2026-12-01;calefacción por suelo radiante;\($0);se dejó la ventana abierta toda la mañana\n" }.joined() + "x;y;z;tejado\n").utf8)
        v.abrir([ArchivoVisible(id: "c", nombre: "c.csv", mime: "text/csv", bytes: d.count, local: true) { _ in d }, Self.texto("t")], en: 0)
        #expect(await esperar { v.puedeGuardar })
        await b.pintar(.milliseconds(500))
        #expect(v.datos == d, "what is saved")
        let t = try #require(Self.hijas(b.ventana.contentView, LienzoTexto.Vista.self).first), l = try #require(t.campo.layoutManager)
        let s = t.campo.string as NSString
        func alto(_ i: Int) -> CGFloat { l.lineFragmentRect(forGlyphAt: l.glyphIndexForCharacter(at: i), effectiveRange: nil).minY }
        func negrita(_ i: Int) -> Bool { (t.campo.textStorage?.attribute(.font, at: i, effectiveRange: nil) as? NSFont)?.fontDescriptor.symbolicTraits.contains(.bold) == true }
        let segunda = s.lineRange(for: NSRange(location: s.range(of: "\n").location + 1, length: 0))
        #expect(alto(segunda.location) == alto(NSMaxRange(segunda) - 2) && t.campo.frame.width > t.contentView.bounds.width)
        #expect(negrita(0) && !negrita(segunda.location))
        m.lienzo?.tamano(.mas)
        #expect(m.escala == 1.25 && negrita(0) && !negrita(segunda.location))
        m.empezarBusqueda()
        m.buscar("tejado")
        #expect(await esperar { m.busqueda?.total == 1 })
        await b.pintar(.milliseconds(200))
        #expect(t.contentView.bounds.minX > 100, "to the result, sideways too")
        t.campo.setSelectedRange(segunda)
        let papeles = NSPasteboard.withUniqueName() // not the person's
        defer { papeles.releaseGlobally() }
        papeles.declareTypes(t.campo.writablePasteboardTypes, owner: nil)
        #expect(t.campo.writeSelection(to: papeles, types: t.campo.writablePasteboardTypes) && papeles.string(forType: .string)?.hasPrefix("2026-12-01  calefacción por suelo radiante") == true)
        m.dejarDeBuscar()
        await b.pintar(.milliseconds(300))
        b.conv.aLaVista = true
        #expect(b.conv.tecla(.derecha) && v.actual?.id == "t")
    }

    /// A long text starts at its top, with the margin over its first line.
    @Test func elTextoLargoEmpiezaArriba() async throws {
        let b = try await montar(CGSize(width: 863, height: 620), tras: 0)
        defer { b.cerrar() }
        b.conv.visor.abrir([Self.texto("t", (0..<4000).map { "Línea \($0) de un texto largo que llega a partirse en el panel\n" }.joined())], en: 0)
        #expect(await esperar { b.conv.visor.puedeGuardar })
        await b.pintar(.milliseconds(700))
        let t = try #require(Self.hijas(b.ventana.contentView, LienzoTexto.Vista.self).first)
        #expect(t.contentView.bounds.minY <= 0.5, "\(t.contentView.bounds.minY)")
    }

    /// The result a third of the way down, and nothing moves sideways if it is seen already.
    @Test func elResultadoSeVeEnSuSitio() async throws {
        let b = try await montar(CGSize(width: 863, height: 620), tras: 0)
        defer { b.cerrar() }
        let v = b.conv.visor, m = v.mandoDocumento
        v.abrir([Self.pdf("p", try Self.papel(alto: 400))], en: 0)
        #expect(await esperar { v.puedeGuardar })
        await b.pintar(.milliseconds(500))
        let p = try #require(Self.hijas(b.ventana.contentView, LienzoPDF.Vista.self).first)
        for _ in 0..<4 { m.lienzo?.tamano(.mas) }
        await b.pintar(.milliseconds(100))
        let clip = try #require(p.documentView?.enclosingScrollView?.contentView)
        clip.scroll(to: NSPoint(x: 30, y: clip.bounds.minY))
        let x = clip.bounds.minX
        m.empezarBusqueda()
        m.buscar("pagina")
        #expect(await esperar { m.busqueda?.sigue == false })
        for paso in [0, 1] {
            if paso > 0 { m.resultado(paso) }
            await b.pintar(.milliseconds(100))
            let s = try #require(p.highlightedSelections?[(m.busqueda?.actual ?? 1) - 1]), pag = try #require(s.pages.first)
            let r = p.convert(s.bounds(for: pag), from: pag)
            let desde = (p.isFlipped ? r.midY : p.bounds.height - r.midY) / p.bounds.height
            #expect((0.25...0.45).contains(desde), "\(desde)")
            #expect(abs(clip.bounds.minX - x) < 1 && r.minX >= 0 && r.maxX <= p.bounds.width, "\(x) → \(clip.bounds.minX)")
        }
        #expect(m.pagina == 2)
    }

    /// Held for a moment while the width changes, and not longer: whoever then goes up without a
    /// wheel (VoiceOver, dragging a selection) is reading, and stays there.
    @Test func loSujetoCaduca() async throws {
        let b = try await montar(CGSize(width: 863, height: 620), tras: 0)
        defer { b.cerrar() }
        let id = b.conv.clave(Self.adjuntos[1], de: Self.conArchivos)
        b.conv.visor.abrir([Self.texto(id)], en: 0)
        await b.pintar(.milliseconds(900))
        b.conv.visor.quitar()
        await b.pintar(.milliseconds(900))
        let scroll = try #require(Self.hijas(b.ventana.contentView, SitioHilo.Sonda.Vista.self).first?.enclosingScrollView)
        #expect(abs(scroll.documentView!.frame.height - scroll.contentView.bounds.maxY) < 24, "at the end, what comes is followed")
        // The event a drag is in, without a run loop to bring it: asking for the next one ends the test's process.
        let app = NSApplication.shared
        app.setValue(try #require(NSEvent.mouseEvent(with: .leftMouseDragged, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: b.ventana.windowNumber,
                                                     context: nil, eventNumber: 0, clickCount: 1, pressure: 1)), forKey: "currentEvent")
        defer { app.setValue(nil, forKey: "currentEvent") }
        try #require(app.currentEvent?.type == .leftMouseDragged)
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY - 300))
        let y = clip.bounds.minY
        b.link.recibir(.conversation(Self.charla(tras: 1)))
        await b.pintar(.milliseconds(500))
        #expect(abs(clip.bounds.minY - y) < 2, "\(y) → \(clip.bounds.minY)")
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

    private final class Delante: NSWindow {
        var delante = true
        var raton = CGPoint(x: 104, y: 100)
        override var isKeyWindow: Bool { delante }
        override var mouseLocationOutsideOfEventStream: NSPoint { raton }
    }

    /// The edge moves and the pointer does not: nobody says that it came or left.
    @Test func elBordeSeMueveSolo() {
        let w = Delante(contentRect: CGRect(x: -10_000, y: -10_000, width: 300, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        defer { w.close() }
        let asa = Asa.Vista(frame: CGRect(x: 100, y: 0, width: 9, height: 300))
        w.contentView?.addSubview(asa)
        asa.updateTrackingAreas()
        #expect(!w.isMovable, "it opened under the pointer")
        asa.setFrameOrigin(CGPoint(x: 200, y: 0))
        asa.updateTrackingAreas()
        #expect(w.isMovable, "it went from under it")
        w.delante = false
        asa.setFrameOrigin(CGPoint(x: 100, y: 0))
        asa.updateTrackingAreas()
        #expect(w.isMovable, "another window is in front")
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
        // The widest row a table draws, many times over.
        let fila = String(repeating: "dato;", count: 2800) + "\n", ancho = Data(String(repeating: fila, count: 30).utf8)
        peor = .zero
        let otra = reloj.now
        b.conv.visor.abrir([ArchivoVisible(id: "k", nombre: "k.csv", mime: "text/csv", bytes: ancho.count, local: true) { _ in ancho }], en: 0)
        while reloj.now - otra < .seconds(4) {
            let a = reloj.now
            await b.pintar(.milliseconds(5))
            peor = max(peor, reloj.now - a)
        }
        print("LINEA_LARGA csv peor=\(peor)")
        guard case .listo(.tabla) = b.conv.visor.estado else { Issue.record("\(b.conv.visor.estado)"); return }
        #expect(b.conv.visor.puedeGuardar && peor < .seconds(1), "\(peor)")
    }
}
#endif
