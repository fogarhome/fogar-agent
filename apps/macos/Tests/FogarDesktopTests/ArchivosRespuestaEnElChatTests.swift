import AppKit
import FogarStandinKit
import FogarWire
import PDFKit
import SwiftUI
import Testing
@testable import FogarDesktop

// The files of a reply with the real chat mounted: what is read stays where it is while they come,
// and what VoiceOver finds. The pictures of every case, only when asked for (`FOGAR_FOTOS`).

#if DEBUG
@Suite(.serialized, .sinCompetir) struct ArchivosRespuestaEnElChat {
    typealias Banco = CuerposPorPantalla.Banco
    typealias Escena = RepintadoPorToken

    static let camino = [deFogar("a7", 0, "a.txt"), deFogar(nil, nil, "grafico.png", error: "attachment_pending")]
    /// 900×900: 220 points where there was a row of 48.
    static let llegado = [deFogar("a7", 0, "a.txt"), deFogar("a7", 1, "grafico.png", bytes: 9000, 900, 900)]

    /// A long chat whose reply with files has `n` rows after it. `historia`: read again, as history.
    static func charla(_ f: [WireReplyFile], tras n: Int, historia: Bool = false) -> WireConversation {
        let largo = (0..<12).flatMap { i -> [WireEntry] in
            [.message(mensaje("Pregunta \(i), con algo más de texto")),
             .turn(Escena.turnoDe("t\(i)", reply: String(repeating: "Una respuesta que ocupa lo suyo y se parte. ", count: 9), acabado: true, pasos: []))]
        }
        return vista(entradas: largo + [.turn(historia ? entrega(turno: "", historia: "a7", f) : entrega(turno: "tf", f))] + largo.prefix(n))
    }

    private func hilo(_ b: Banco) throws -> NSScrollView {
        try #require(PanelEnElChat.hijas(b.ventana.contentView, SitioHilo.Sonda.Vista.self).first?.enclosingScrollView)
    }

    /// What is read does not move when a turn ends with files, nor when one on its way comes: at the
    /// end, the end is followed; further up or down, the first line in sight stays. Also when it comes
    /// with the whole chat read again (`historia`), as the agent does for one that did not say its message.
    @Test(arguments: [(0, 0.0), (0, 700), (4, 60), (6, 400)], [false, true]) func loQueSeLeeNoSeMueve(_ donde: (tras: Int, sube: Double), historia: Bool) async throws {
        let (n, sube) = donde
        let b = try await Banco(.chat, tamano: CGSize(width: 1000, height: 620))
        defer { b.cerrar() }
        b.link.recibir(.conversation(Self.charla([], tras: n)))
        await b.pintar(.milliseconds(600))
        let scroll = try hilo(b), clip = scroll.contentView
        if sube > 0 {
            clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY - sube))
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll) // the person's
            await b.pintar(.milliseconds(300))
        }
        func filas() -> [SitioHilo.Ancla.Vista] { PanelEnElChat.hijas(b.ventana.contentView, SitioHilo.Ancla.Vista.self).filter { $0.id == nil && !$0.visibleRect.isEmpty } }
        func alto(_ v: NSView) -> CGFloat { v.convert(v.bounds, to: clip).minY - clip.bounds.minY }
        for f in [Self.camino, Self.llegado] {
            let leida = try #require(filas().filter { alto($0) >= 0 }.min { alto($0) < alto($1) })
            let antes = alto(leida)
            b.link.recibir(.conversation(Self.charla(f, tras: n, historia: historia && f == Self.llegado)))
            await b.pintar(.milliseconds(900))
            let falta = (scroll.documentView?.frame.height ?? 0) - clip.bounds.maxY
            if sube == 0 { #expect(falta < 24, "the end is followed") } else { #expect(abs(alto(leida) - antes) < 1.5, "\(antes) → \(alto(leida))") }
        }
    }

    /// What the person writes is shown from further up, also when it pushes a reply with files out of a full view.
    @Test func loQueEscriboSeVe() async throws {
        let b = try await Banco(.chat, tamano: CGSize(width: 1000, height: 620))
        defer { b.cerrar() }
        let lleno = [.turn(entrega(turno: "tf", Self.llegado))] + Self.charla([], tras: 0).entries
        b.link.recibir(.conversation(vista(entradas: lleno)))
        await b.pintar(.milliseconds(600))
        let scroll = try hilo(b), clip = scroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY - 700))
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll) // the person's
        await b.pintar(.milliseconds(300))
        let mio = WireMessage(id: "mio", text: "Esto lo escribo ahora", mine: true, from_name: nil, state: .delivered, error_code: nil, history_id: nil, attachments: [])
        b.link.recibir(.conversation(vista(entradas: lleno.dropFirst() + [.message(mio)])))
        await b.pintar(.milliseconds(900))
        let falta = (scroll.documentView?.frame.height ?? 0) - clip.bounds.maxY
        #expect(falta < 24, "\(falta) points under what is seen")
    }

    /// An image that cannot be brought becomes a row: what is read stays.
    @Test func laImagenQueNoVieneNoMueve() async throws {
        let puerta = DispatchSemaphore(value: 0)
        let b = try await Banco(.chat, tamano: CGSize(width: 1000, height: 620)) { _ in
            puerta.wait()
            puerta.signal()
            return PasarelaSimulada.partes(.error(404, "attachment_not_found"))
        }
        defer { puerta.signal(); b.cerrar() }
        b.link.recibir(.conversation(Self.charla([deFogar("a7", 0, "g.png", 900, 300)], tras: 4)))
        await b.pintar(.milliseconds(600))
        let scroll = try hilo(b), clip = scroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY - 60))
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll) // the person's
        await b.pintar(.milliseconds(300))
        func filas() -> [SitioHilo.Ancla.Vista] { PanelEnElChat.hijas(b.ventana.contentView, SitioHilo.Ancla.Vista.self).filter { $0.id == nil && !$0.visibleRect.isEmpty } }
        func alto(_ v: NSView) -> CGFloat { v.convert(v.bounds, to: clip).minY - clip.bounds.minY }
        let leida = try #require(filas().filter { alto($0) >= 0 }.min { alto($0) < alto($1) })
        let antes = alto(leida), total = scroll.documentView?.frame.height ?? 0
        puerta.signal()
        await b.pintar(.milliseconds(1200))
        #expect((scroll.documentView?.frame.height ?? 0) < total - 30, "it is a row now")
        #expect(abs(alto(leida) - antes) < 1.5, "\(antes) → \(alto(leida))")
    }

    /// Nothing is drawn of what is not there: a gateway without files, a reply without text.
    @Test func soloLoQueHay() async throws {
        let b = try await Banco(.chat)
        defer { b.cerrar() }
        func pinta(_ t: WireTurn) async -> [String: Int] {
            b.link.recibir(.conversation(vista(entradas: [])))
            return await b.contar(.chat, "solo") { b.link.recibir(.conversation(vista(entradas: [.message(mensaje("Hola")), .turn(t)]))) }
        }
        let sin = await pinta(entrega([]))
        #expect(sin["ArchivosRespuesta"] == nil && sin["AdjuntoVisto"] == nil && sin["BotonCopiar", default: 0] > 0, "\(sin)")
        let solo = await pinta(entrega([deFogar("a7", 0)], reply: ""))
        #expect(solo["AdjuntoVisto", default: 0] > 0 && solo["GuardarTodos"] == nil && solo["BotonCopiar"] == nil && solo["BotonEscuchar"] == nil && solo["RespuestaBloques"] == nil, "\(solo)")
        let fuera = await pinta(entrega([], fuera: 2)) // they did not fit in the frame
        #expect(fuera["ArchivosRespuesta", default: 0] > 0 && fuera["AdjuntoVisto"] == nil)
    }

    /// One that nobody could look for, and then it is there with the same index: its picture comes.
    @Test func laImagenQueVuelveSePide() async throws {
        let pedidos = Registro()
        let b = try await Banco(.chat) { sub in pedidos.anotar(.withdraw(WireWithdraw(message_id: sub ?? ""))); return PasarelaSimulada.partes(.error(404, "attachment_not_found")) }
        defer { b.cerrar() }
        func llega(_ error: String?) async {
            b.link.recibir(.conversation(vista([entrega([deFogar("a7", 0, "g.png", error: error)])])))
            await b.pintar(.milliseconds(400))
        }
        await llega("orchestrator_unavailable")
        #expect(pedidos.pedidos.isEmpty, "what is not there is not asked for")
        await llega(nil)
        #expect(await esperar { pedidos.pedidos == [.withdraw(WireWithdraw(message_id: "a7/0"))] })
    }

    // MARK: Pictures

    @Test(.enabled(if: ProcessInfo.processInfo.environment["FOGAR_FOTOS"] != nil), arguments: [true, false], [CGSize(width: 1440, height: 900), CGSize(width: 940, height: 620)])
    func fotos(_ oscuro: Bool, _ tamano: CGSize) async throws {
        let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["FOGAR_FOTOS"] ?? "")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Tipo.registrar()
        for caso in CasoArchivos.allCases {
            var sim = ConversacionSimulada()
            let conv = sim.crearVacio()
            _ = sim.abrir(conv)
            _ = sim.mensaje("¿Me lo mandas?", en: conv, mio: true, de: nil)
            let id = sim.abrirTurno(source: .mine, en: conv)
            sim.texto(id, caso.respuesta.texto)
            sim.entregar(id, caso)
            _ = sim.cerrar(id, .done)
            var luego = sim
            luego.llegan(id)
            let gateway = luego
            let b = try await Banco(.chat, esquema: oscuro ? .dark : .light, tamano: tamano, entera: true) { gateway.pedirArchivo($0) }
            defer { b.cerrar() }
            func foto(_ momento: String) async throws {
                await b.pintar(.milliseconds(900))
                try b.foto().write(to: dir.appending(path: "\(oscuro ? "oscuro" : "claro")-\(tamano.width > 1000 ? "grande" : "minima")-\(caso.rawValue)\(momento).png"))
            }
            func poner(_ s: ConversacionSimulada) { b.link.recibir(.conversation(vista(entradas: s.entries))) }
            poner(sim)
            try await foto("")
            if caso == .pendiente || caso == .falla {
                poner(luego)
                try await foto("-despues")
            }
            guard caso == .varios, let t = sim.turno(id) else { continue }
            let todos = b.conv.archivos(de: t)
            b.conv.ver(todos[0], entre: todos)
            #expect(await esperar { b.conv.visor.puedeGuardar })
            // PDFKit's pages are not in a picture taken off the screen: what they are is looked at.
            guard case .listo(.pdf(let doc)) = b.conv.visor.estado else { Issue.record("not a PDF"); continue }
            #expect(doc.pageCount == 3 && doc.string?.contains("página 3 de 3") == true)
            try await foto("-visor-pdf")
            b.conv.visor.siguiente()
            #expect(await esperar { b.conv.visor.puedeGuardar })
            try await foto("-visor-imagen")
            b.conv.visor.siguiente()
            #expect(await esperar { b.conv.visor.puedeGuardar })
            try await foto("-visor-csv")
            b.conv.visor.cerrar()
            b.conv.carpeta = { _ in URL(fileURLWithPath: "/no-existe") }
            b.conv.guardarTodosAhora(todos)
            #expect(await esperar { b.conv.aviso != nil })
            try await foto("-no-se-guardan")
        }
    }
}
#endif
