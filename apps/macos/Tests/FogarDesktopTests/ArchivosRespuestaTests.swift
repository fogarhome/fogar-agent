import AppKit
import FogarWire
import SwiftUI
import Testing
@testable import FogarDesktop

// The files Fogar leaves in a reply (IPC v28): which one each is, what is said of the ones that
// cannot be had, the viewer while they change, and «Guardar todos».

nonisolated func deFogar(_ mensaje: String?, _ i: UInt32?, _ nombre: String = "a.txt", mime: String? = nil, bytes: UInt32 = 4,
                         _ w: UInt32? = nil, _ h: UInt32? = nil, error: String? = nil) -> WireReplyFile {
    let suyo = ["txt": "text/plain", "pdf": "application/pdf", "png": "image/png", "zip": "application/zip"][(nombre as NSString).pathExtension]
    return WireReplyFile(message_id: mensaje, index: i, name: nombre, mime: mime ?? suyo ?? "image/svg+xml", size: bytes, width: w, height: h, error: error)
}

nonisolated func entrega(turno id: String = "t1", historia: String? = nil, _ files: [WireReplyFile], reply: String = "Aquí lo tienes.",
                         fuera: UInt32 = 0, fin: WireOutcome? = .done) -> WireTurn {
    WireTurn(turn_id: id, source: .mine, by_name: nil, by_self: true, reply: reply, progress: nil, tool: nil, outcome: fin,
             error_code: nil, history_id: historia, steps: [], files: files, files_left_out: fuera)
}

/// A file of a person's message, by its position in it.
extension Conversacion {
    private func hilo(_ a: WireAttachment, _ m: WireMessage) -> ArchivoHilo { archivos(de: m)[m.attachments.firstIndex(of: a)!] }
    func clave(_ a: WireAttachment, de m: WireMessage) -> String { hilo(a, m).id }
    func archivo(_ a: WireAttachment, de m: WireMessage) -> ArchivoVisible? { archivo(hilo(a, m)) }
    func miniatura(_ a: WireAttachment, de m: WireMessage) async throws(FalloPasarela) -> CGImage { try await miniatura(hilo(a, m)) }
    func ver(_ a: WireAttachment, de m: WireMessage) { ver(hilo(a, m), entre: archivos(de: m)) }
}

/// What the gateway was asked for, and what it gives: each file says its own name (`a7/0`).
nonisolated private final class Reparto: @unchecked Sendable {
    private let lock = NSLock()
    private var _pedidos: [String] = []
    private var _fallos: [String: [WireResponse]] = [:]
    var pedidos: [String] { lock.withLock { _pedidos } }
    /// The next answers to `sub`, then it comes.
    func fallar(_ sub: String, _ r: WireResponse...) { lock.withLock { _fallos[sub] = r } }
    static func no(_ estado: UInt16, _ codigo: String) -> WireResponse {
        .gatewayPart(WireGatewayPart(status: estado, text: #"{"detail":"\#(codigo)"}"#, last: true))
    }
    func dar(_ sub: String) -> WireResponse {
        lock.withLock {
            _pedidos.append(sub)
            if var f = _fallos[sub], !f.isEmpty { let r = f.removeFirst(); _fallos[sub] = f; return r }
            return .gatewayPart(WireGatewayPart(status: 200, text: Data(sub.utf8).base64EncodedString(), last: true))
        }
    }
}

@Suite(.serialized) struct ArchivosDeUnaRespuesta {
    private func montar(_ r: Reparto = Reparto(), pausa: Duration? = nil) async throws -> (FakeAgent, ConversationLink, Conversacion) {
        let base = agenteConversacion(Registro(), inicial: vista())
        let agente = try FakeAgent(pausa: { if case .gatewayCall = $0 { pausa } else { nil } }) { req in
            guard case .gatewayCall(let g) = req, g.op == .messageFile else { return base(req) }
            return [r.dar(g.sub ?? "")]
        }
        let (link, conv) = try await conectar(agente)
        #expect(await esperar { conv.cabecera?.id == "c1" })
        return (agente, link, conv)
    }

    private func carpeta() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("fogar-todos-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    @Test func cualEsCadaUno() async throws {
        let (agente, link, conv) = try await montar()
        defer { link.stop() }
        // The same index in two messages, and twice the same name: they are four.
        let t = entrega([deFogar("a6", 0), deFogar("a7", 0), deFogar("a7", 1), deFogar(nil, nil, "b.pdf", error: "attachment_pending"),
                         deFogar(nil, nil, "b.pdf", error: "attachment_pending")])
        let todos = conv.archivos(de: t)
        #expect(Set(todos.map(\.id)).count == 5 && todos.map(\.nombre) == ["a.txt", "a.txt", "a.txt", "b.pdf", "b.pdf"], "in Fogar's order")
        // Live or from the history, alone or with the rest, it is the same one.
        #expect(conv.archivos(de: entrega(turno: "", historia: "a7", [deFogar("a7", 0)]))[0].id == todos[1].id)
        // Come, it is another: its picture is asked for.
        #expect(!todos.map(\.id).contains(conv.archivos(de: entrega([deFogar("a7", 2, "b.pdf")]))[0].id))
        // One the gateway says twice is one.
        #expect(conv.archivos(de: entrega([deFogar("a7", 0), deFogar("a7", 0)])).count == 1)
        await conv.abrir("c2")
        #expect(await esperar { conv.cabecera?.id == "c2" })
        #expect(conv.archivos(de: t)[0].id != todos[0].id)
        // Its name is never a path, here or on the disk.
        #expect(conv.archivos(de: entrega([deFogar("a7", 0, "../../.ssh/claves", mime: "x/y")]))[0].nombre == "-..-.ssh-claves")
        #expect(!"\(todos)".contains("a.txt"), "never in a log")
        withExtendedLifetime(agente) {}
    }

    /// The contract's codes, and one it does not have yet.
    @Test func elErrorDeCadaUno() async throws {
        for (c, f) in ["attachment_pending": FalloVisor.llegando, "attachment_not_delivered": .noEntregado, "attachment_not_found": .yaNoExiste,
                       "attachment_deleted": .borrado, "attachment_expired": .caducado, "attachment_too_large": .demasiadoGrande,
                       "attachment_not_allowed": .noPermitido, "algo_nuevo": .noEntregado,
                       "orchestrator_unavailable": .noLlega(.rechazado(503, codigo: "orchestrator_unavailable"))] {
            #expect(FalloVisor(codigo: c) == f, "\(c)")
            // Nothing is pressed there: no «try again», and always something that can be done.
            let dicho = f.enFila
            #expect(dicho.hasSuffix(".") && !dicho.contains("prueba otra vez") && dicho.count > 30, "\(c): \(dicho)")
        }
        #expect(FalloVisor.llegando.enFila.count < 48, "one line, as a file's: what comes takes its room")
        let r = Reparto()
        let (agente, link, conv) = try await montar(r)
        defer { link.stop() }
        let t = entrega([deFogar("a7", 0), deFogar("a7", 1, "b.txt", error: "attachment_deleted"), deFogar("a7", 2, "c.txt"), deFogar(nil, 3), deFogar("a7", nil)])
        let todos = conv.archivos(de: t)
        #expect(todos.map(\.fallo) == [nil, .borrado, nil, .noEntregado, .noEntregado], "without what to ask with, it did not come")
        // Only what can be seen is gone through.
        conv.ver(todos[2], entre: todos)
        #expect(conv.visor.archivos.map(\.nombre) == ["a.txt", "c.txt"] && conv.visor.posicion == 1)
        #expect(await esperar { conv.visor.texto == "a7/2" })
        conv.visor.cerrar()
        conv.ver(todos[1], entre: todos)
        #expect(conv.visor.abierto == nil && r.pedidos == ["a7/2"])
        withExtendedLifetime(agente) {}
    }

    /// A reply that is only a file has nothing to copy nor to hear, and VoiceOver says its files.
    @Test func soloUnArchivo() {
        #expect(!Conversacion.escuchable(entrega([deFogar("a7", 0)], reply: "")))
        #expect(!Conversacion.escuchable(entrega([deFogar("a7", 0)], reply: " \n")))
        #expect(Conversacion.escuchable(entrega([deFogar("a7", 0)])))
        func dicho(_ t: WireTurn) -> String? { ResumenEntradas([.turn(t)]).ultimosArchivos }
        #expect(dicho(entrega([deFogar("a7", 0, "informe.pdf", mime: "application/pdf")], reply: "")) == "Archivo: informe.pdf.")
        #expect(dicho(entrega([deFogar("a7", 0), deFogar("a7", 1, "b.txt"), deFogar(nil, nil, "c.png", error: "attachment_pending"),
                               deFogar("a7", 3, "d.svg", error: "attachment_not_allowed")], fuera: 2))
            == "Archivos: a.txt y b.txt. Todavía no ha llegado: c.png. No se puede ver: d.svg. Hay al menos 2 archivos más que aquí no caben. Pídeselos a Fogar en otro mensaje.")
        #expect(dicho(entrega([])) == nil && dicho(entrega([deFogar("a7", 0)], fin: nil)) == nil)
        #expect(ResumenEntradas([.turn(entrega([deFogar("a7", 0)]))]).ultimaHecha == "Aquí lo tienes.", "its text is not read again when one comes")
    }

    /// VoiceOver hears that a file is on its way and, once, that it came: also when the chat was read
    /// again for it and the reply is history. Of a chat that is only opened, nothing.
    @Test func laVozDiceQueLlego() {
        var voz = VozRespuesta(), antes = VozRespuesta.Dicha(chat: "c1")
        func oye(_ t: WireTurn?, chat: String = "c1") -> String? {
            let r = VozRespuesta.Dicha(chat: chat, t.map { ResumenEntradas([.turn($0)]) } ?? .init())
            defer { antes = r }
            return antes == r ? nil : voz.oir(r, antes: antes)
        }
        let camino = [deFogar(nil, nil, "b.pdf", error: "attachment_pending")], llegado = [deFogar("a7", 0, "b.pdf")]
        #expect(oye(entrega(camino)) == "Fogar: Aquí lo tienes.. Todavía no ha llegado: b.pdf.")
        #expect(oye(nil) == nil) // while it is read
        #expect(oye(entrega(turno: "", historia: "a7", camino)) == nil, "said already")
        #expect(oye(nil) == nil)
        #expect(oye(entrega(turno: "", historia: "a7", llegado)) == "Fogar: Archivo: b.pdf.")
        #expect(oye(nil) == nil && oye(entrega(turno: "", historia: "a7", llegado)) == nil)
        // In place, alone.
        _ = oye(entrega(turno: "t2", camino, reply: "Otro."))
        #expect(oye(entrega(turno: "t2", llegado, reply: "Otro.")) == "Fogar: Archivo: b.pdf.")
        // Another chat's history is not news, nor this one's on coming back to it.
        _ = oye(entrega(turno: "t3", camino, reply: "Y otro."))
        #expect(oye(nil, chat: "c2") == nil && oye(entrega(turno: "", historia: "b1", llegado), chat: "c2") == nil)
        #expect(oye(nil) == nil && oye(entrega(turno: "", historia: "a7", llegado)) == nil)
        // The chat went on elsewhere: another reply's file did not just come.
        for otra in [entrega(turno: "", historia: "a9", [deFogar("a9", 0, "b.pdf")], reply: "De otra cosa."),
                     entrega(turno: "", historia: "a9", [deFogar("a9", 0, "z.pdf")], reply: ""), entrega(turno: "", historia: "a9", [], reply: "Nada.")] {
            _ = oye(entrega(turno: "t4", camino, reply: "El cuarto."))
            #expect(oye(nil) == nil && oye(otra) == nil)
            #expect(oye(nil) == nil && oye(entrega(turno: "", historia: "a7", llegado, reply: "El cuarto.")) == nil, "nor later")
        }
        // A turn of several messages is several replies in the history: the last one has it.
        _ = oye(entrega(turno: "t5", [deFogar("a5", 0)] + camino, reply: "Miro. Aquí está."))
        #expect(oye(nil) == nil && oye(entrega(turno: "", historia: "a7", llegado, reply: "Aquí está.")) == "Fogar: Archivo: b.pdf.")
    }

    /// One on its way comes, and another goes, with the viewer open.
    @Test func elVisorSigueALaRespuesta() async throws {
        let (agente, link, conv) = try await montar()
        defer { link.stop() }
        var sujeta = 0
        conv.visor.alMover = { if $0 == nil { sujeta += 1 } }
        func llega(_ t: WireTurn...) { link.recibir(.conversation(vista(t))) }
        let a = deFogar("a7", 0), b = deFogar("a7", 1, "b.txt"), camino = deFogar("a7", nil, "b.txt", error: "attachment_pending")
        llega(entrega([a, camino]))
        #expect(sujeta == 0)
        let uno = conv.archivos(de: entrega([a, camino]))
        conv.ver(uno[0], entre: uno)
        #expect(await esperar { conv.visor.texto == "a7/0" } && !conv.visor.haySiguiente)
        sujeta = 0
        llega(entrega([a, camino], reply: "Aquí lo tienes. Y más."))
        #expect(sujeta == 0, "the text is not the files")
        llega(entrega([a, b]))
        #expect(sujeta == 1, "what is read keeps its place")
        #expect(conv.visor.texto == "a7/0" && conv.visor.archivos.map(\.nombre) == ["a.txt", "b.txt"] && conv.visor.haySiguiente)
        // The same reply from the history, now in two messages: nothing is gone.
        llega(entrega(turno: "", historia: "a7", [a, b]))
        #expect(conv.visor.texto == "a7/0" && conv.aviso == nil)
        // Its reply is still there and it is not in it.
        llega(entrega(turno: "", historia: "a7", [b]))
        #expect(conv.visor.cerrado && conv.aviso?.contains("a.txt") == true)
        // It is there with a reason: it is said.
        let dos = conv.archivos(de: entrega([b]))
        conv.ver(dos[0], entre: dos)
        #expect(await esperar { conv.visor.texto == "a7/1" })
        llega(entrega(turno: "", historia: "a7", [deFogar("a7", 1, "b.txt", error: "attachment_deleted")]))
        #expect(conv.visor.cerrado && conv.aviso?.contains("se ha borrado") == true)
        // Listed no longer because it does not fit: it is there.
        llega(entrega([a]))
        conv.ver(uno[0], entre: [uno[0]])
        #expect(await esperar { conv.visor.texto == "a7/0" })
        let dicho = conv.aviso
        llega(entrega([], fuera: 1))
        #expect(conv.visor.texto == "a7/0" && conv.aviso == dicho)
        // A reply that leaves the view (it is long) takes nothing with it.
        llega(entrega([a]))
        conv.ver(uno[0], entre: [uno[0]])
        #expect(await esperar { conv.visor.texto == "a7/0" })
        llega(entrega(turno: "t9", [deFogar("a9", 0)]))
        #expect(conv.visor.texto == "a7/0")
        // Nor a turn that a message folded into it splits in two.
        llega(entrega([], reply: "Voy."), entrega([a]))
        #expect(conv.visor.texto == "a7/0")
        withExtendedLifetime(agente) {}
    }

    /// An older page brings replies with files, opened as any other.
    @Test func enUnaPaginaAntigua() async throws {
        let r = Reparto()
        let base = agenteConversacion(Registro(), inicial: vista([entrega([deFogar("a7", 0)])], masAntiguos: true, desde: "a7"))
        let agente = try FakeAgent { req in
            switch req {
            case .gatewayCall(let g) where g.op == .messageFile: [r.dar(g.sub ?? "")]
            case .loadOlder: [.olderPage(WireOlderPage(conversation: "c1", entries: [.turn(entrega(turno: "", historia: "a1", [deFogar("a1", 0), deFogar("a1", 1, "b.txt")]))], has_more: false, next: nil))]
            default: base(req)
            }
        }
        let (link, conv) = try await conectar(agente)
        defer { link.stop() }
        #expect(await esperar { conv.hayMasAntiguos })
        await conv.verMasAntiguos()
        guard case .turn(let t)? = conv.anteriores.first else { Issue.record("no page"); return }
        let todos = conv.archivos(de: t)
        conv.ver(todos[1], entre: todos)
        #expect(await esperar { conv.visor.texto == "a1/1" } && conv.visor.archivos.count == 2)
        // Its reply is not in the agent's view: what changes there does not close it.
        link.recibir(.conversation(vista([entrega([deFogar("a7", 0), deFogar("a7", 1, "c.txt")])], masAntiguos: true, desde: "a7")))
        #expect(conv.visor.texto == "a1/1" && conv.aviso == nil)
        withExtendedLifetime(agente) {}
    }

    @Test func guardarTodos() async throws {
        let r = Reparto()
        r.fallar("a7/1", Reparto.no(410, "attachment_deleted"))
        // Too many at once is no failure: it is asked for again.
        r.fallar("a7/2", .gatewayFailed(WireGatewayFailed(reason: .busy)), .gatewayFailed(WireGatewayFailed(reason: .busy)))
        let (agente, link, conv) = try await montar(r)
        defer { link.stop() }
        let dir = try carpeta()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("mío".utf8).write(to: dir.appendingPathComponent("a.txt"))
        var preguntas: [Int] = []
        var responde: CheckedContinuation<URL?, Never>?
        conv.carpeta = { n in preguntas.append(n); return await withCheckedContinuation { responde = $0 } }
        let todos = conv.archivos(de: entrega([
            deFogar("a7", 0), deFogar("a7", 1, "ido.txt"), deFogar("a7", 2, "A.txt"), deFogar("a6", 0, "../../fuera.txt"),
            deFogar("a7", 3, "x.svg", error: "attachment_not_allowed"), deFogar("a7", 4, "enorme.txt", bytes: 7 << 20)]))
        for _ in 0..<3 { conv.guardarTodosAhora(todos) }
        #expect(await esperar { responde != nil })
        #expect(preguntas == [4], "asked once, for those that can be saved")
        responde?.resume(returning: dir)
        #expect(await esperar { conv.guardandoTodos != nil })
        conv.guardarTodosAhora(todos)
        #expect(await esperar { conv.guardandoTodos == nil })
        #expect(preguntas == [4])
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: dir.path)) == ["a.txt", "a 2.txt", "A 3.txt", "-..-fuera.txt"])
        func dice(_ n: String) throws -> String { String(decoding: try Data(contentsOf: dir.appendingPathComponent(n)), as: UTF8.self) }
        #expect(try dice("a.txt") == "mío" && dice("a 2.txt") == "a7/0" && dice("A 3.txt") == "a7/2" && dice("-..-fuera.txt") == "a6/0")
        #expect(try dir.appendingPathComponent("a 2.txt").resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        #expect(conv.aviso == "Se han guardado 3 de 4. ido.txt: Este archivo se ha borrado. Pídele a Fogar que lo haga otra vez.")
        #expect(r.pedidos == ["a7/0", "a7/1", "a7/2", "a7/2", "a7/2", "a6/0"], "one after another")
        // Nowhere to write: each is told, once for all.
        responde = nil
        conv.guardarTodosAhora(todos)
        #expect(await esperar { responde != nil })
        responde?.resume(returning: URL(fileURLWithPath: "/no-existe"))
        #expect(await esperar { conv.aviso?.hasPrefix("No se ha guardado ninguno. a.txt, ido.txt, A.txt y ") == true })
        #expect(conv.guardandoTodos == nil && conv.aviso?.hasSuffix("No se puede escribir ahí. Prueba en otro sitio.") == true)
        // What is said meanwhile of something else stays; what was said before, goes.
        responde = nil
        let ocupado = WireResponse.gatewayFailed(WireGatewayFailed(reason: .busy)), bien = [todos[0], todos[2]]
        r.fallar("a7/0", ocupado, ocupado)
        conv.guardarTodosAhora(bien)
        #expect(await esperar { responde != nil })
        responde?.resume(returning: dir)
        #expect(await esperar { conv.guardandoTodos != nil } && conv.aviso == nil)
        conv.ver(todos[0], entre: [])
        let ajeno = conv.aviso
        #expect(ajeno != nil && conv.guardandoTodos != nil)
        #expect(await esperar { conv.guardandoTodos == nil } && conv.aviso == ajeno)
        r.fallar("a7/0", ocupado, ocupado)
        conv.donde = { _ in dir.appendingPathComponent("suelto.txt") }
        conv.guardarAhora(todos[0])
        #expect(await esperar { conv.visor.guardando != nil } && conv.aviso == nil)
        conv.ver(todos[0], entre: [])
        #expect(await esperar { conv.visor.guardando == nil } && conv.aviso == ajeno)
        // Said with the panel open, also stays.
        responde = nil
        r.fallar("a7/0", ocupado, ocupado)
        conv.guardarTodosAhora(bien)
        #expect(await esperar { responde != nil } && conv.aviso == nil)
        conv.ver(todos[0], entre: [])
        responde?.resume(returning: dir)
        #expect(await esperar { conv.guardandoTodos != nil })
        #expect(await esperar { conv.guardandoTodos == nil } && conv.aviso == ajeno)
        let otro = dir.appendingPathComponent("otro.txt")
        conv.donde = { _ in
            #expect(conv.aviso == nil)
            conv.ver(todos[0], entre: [])
            return otro
        }
        conv.guardarAhora(todos[0])
        #expect(await esperar { FileManager.default.fileExists(atPath: otro.path) && conv.visor.guardando == nil } && conv.aviso == ajeno)
        // Said no: nothing.
        responde = nil
        conv.guardarTodosAhora(todos)
        #expect(await esperar { responde != nil })
        let antes = r.pedidos.count
        responde?.resume(returning: nil)
        try await Task.sleep(for: .milliseconds(100))
        #expect(conv.guardandoTodos == nil && r.pedidos.count == antes)
        withExtendedLifetime(agente) {}
    }

    /// Another account while they come: nothing more is asked for nor written, nor said to it.
    @Test func otraCuentaLoPara() async throws {
        let r = Reparto()
        let (agente, link, conv) = try await montar(r, pausa: .milliseconds(400))
        defer { link.stop() }
        let dir = try carpeta()
        defer { try? FileManager.default.removeItem(at: dir) }
        conv.carpeta = { _ in dir }
        conv.guardarTodosAhora(conv.archivos(de: entrega([deFogar("a7", 0), deFogar("a7", 1, "b.txt"), deFogar("a7", 2, "c.txt")])))
        #expect(await esperar { conv.guardandoTodos?.total == 3 })
        conv.olvidarCuenta()
        #expect(conv.guardandoTodos == nil, "the next person is not told of it")
        try await Task.sleep(for: .milliseconds(900))
        #expect(r.pedidos.count == 1 && conv.aviso == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        withExtendedLifetime(agente) {}
    }
}

@Suite struct NombresEnElDisco {
    @Test func sinSitioSeDice() {
        #expect(Textos.noGuardado(CocoaError(.fileWriteOutOfSpace)) == "No queda sitio en ese disco. Libera espacio o guárdalo en otro.")
        #expect(Textos.noGuardado(CocoaError(.fileWriteNoPermission)) == "No se puede escribir ahí. Prueba en otro sitio.")
    }

    @Test func unNombreLarguisimoCabe() async throws {
        let largo = Adjuntar.nombreArchivo(String(repeating: "informe-📊-", count: 60) + ".pdf", mime: "application/pdf")
        #expect(largo.utf8.count <= 240 && largo.hasSuffix(".pdf") && largo.hasPrefix("informe-📊-"))
        #expect(Adjuntar.nombreArchivo("a." + String(repeating: "x", count: 400), mime: "x/y").utf8.count <= 240)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fogar-largo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for _ in 0..<2 { try await Adjuntar.guardar(Data([1]), como: largo, enCarpeta: dir) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 2)
        // A link that leads nowhere is something that is there: not followed nor written over.
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("x"), withDestinationURL: dir.appendingPathComponent("nada"))
        try await Adjuntar.guardar(Data([2]), como: "x", enCarpeta: dir)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("nada").path))
        #expect(try Data(contentsOf: dir.appendingPathComponent("x 2")) == Data([2]))
    }
}
