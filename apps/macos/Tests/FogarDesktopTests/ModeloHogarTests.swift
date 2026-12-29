import FogarWire
import Foundation
import Testing
@testable import FogarDesktop

/// The pairing codes and one device of a scripted gateway.
private nonisolated final class Codigos: @unchecked Sendable {
    private let candado = NSLock()
    private var estados: [String: String] = [:]
    private var miradas = 0
    private var huella = "aaaa"
    var abiertos: Int { candado.withLock { estados.values.count { $0 == "open" } } }

    /// `usaTras`: a device uses the code at that look. `caben`: open at once.
    func responder(usaTras: Int = .max, caben: Int = 5) -> @Sendable (WireRequest) -> [WireResponse] {
        { [self] req in
            if case .hello = req { return [.hello(WireHello(version: ipcVersion))] }
            guard case .gatewayCall(let g) = req else { return [.refused(WireRefused(reason: "not here"))] }
            func parte(_ s: UInt16, _ t: String) -> [WireResponse] { [.gatewayPart(WireGatewayPart(status: s, text: t, last: true))] }
            func ficha(_ id: String) -> String {
                let e = estados[id] ?? "cancelled"
                return #"{"id":"\#(id)","state":"\#(e)","client_id":"d-9","client_name":"Altavoz"}"#
            }
            return candado.withLock {
                switch g.op {
                case .pairingOpen:
                    if estados.values.count(where: { $0 == "open" }) >= caben { return parte(409, #"{"detail":"too_many"}"#) }
                    let id = "p-\(estados.count + 1)"
                    estados[id] = "open"
                    return parte(201, #"{"id":"\#(id)","state":"open","code":"00000\#(estados.count)"}"#)
                case .pairing:
                    miradas += 1
                    if miradas >= usaTras { estados[g.id ?? ""] = "used" }
                    return parte(200, ficha(g.id ?? ""))
                case .pairings: return parte(200, "[" + estados.keys.map(ficha).joined(separator: ",") + "]")
                case .pairingCancel:
                    guard estados[g.id ?? ""] == "open" else { return parte(404, #"{"detail":"not_found"}"#) }
                    estados[g.id ?? ""] = "cancelled"
                    return parte(204, "")
                case .deviceRotateKey:
                    huella = "bbbb"
                    return [.gatewayFailed(WireGatewayFailed(reason: .timeout))]
                case .devices: return parte(200, #"[{"id":"d","name":"Altavoz","key_fp":"\#(huella)","is_active":true}]"#)
                default: return parte(404, #"{"detail":"not_found"}"#)
                }
            }
        }
    }
}

@Suite struct ModeloHogarTests {
    /// The fake agent listens a moment after it is made: its socket says when.
    private func pasarela(_ a: FakeAgent) async -> Pasarela {
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: a.path) { try? await Task.sleep(for: .milliseconds(20)) }
        return Pasarela(socketPath: a.path, verificacion: .rutaYUsuario)
    }

    @Test func unCodigoSeUsaOCaduca() async throws {
        let c = Codigos(), a = try FakeAgent(c.responder(usaTras: 2))
        let m = ModeloCodigo(await pasarela(a), ritmo: .milliseconds(20))
        await m.abrir()
        #expect(m.estado == .abierto && m.codigo == "000001" && (590...595).contains(m.quedan()))
        await m.vigilar()
        #expect(m.estado == .usado(id: "d-9", nombre: "Altavoz") && m.codigo == nil)

        let d = Codigos(), b = try FakeAgent(d.responder())
        let n = ModeloCodigo(await pasarela(b), dura: .milliseconds(50), ritmo: .milliseconds(60))
        await n.abrir()
        await n.vigilar()
        #expect(n.estado == .caducado && n.codigo == nil)
    }

    @Test func ningunCodigoQuedaAbiertoSinVerse() async throws {
        let c = Codigos(), a = try FakeAgent(c.responder())
        let m = ModeloCodigo(await pasarela(a))
        await m.abrir()
        await m.cambiar(PermisosCodigo(controlar: true))
        #expect(m.codigo == "000002" && c.abiertos == 1)
        // Closed while another one was on its way.
        async let otro: Void = m.abrir()
        while m.estado != .abriendo { await Task.yield() }
        await m.cerrar()
        await otro
        #expect(m.estado == .anulado && c.abiertos == 0)
    }

    @Test func sinSitioSeAnulanLosAbiertos() async throws {
        let c = Codigos(), a = try FakeAgent(c.responder(caben: 1))
        await ModeloCodigo(pasarela(a)).abrir()
        let m = ModeloCodigo(await pasarela(a))
        await m.abrir()
        #expect(m.estado == .lleno)
        await m.anularAbiertos()
        #expect(m.estado == .abierto && c.abiertos == 1)
    }

    /// `me` names its device with little more than the id.
    @Test func quienSoySeEntiende() throws {
        let yo = try JSONDecoder().decode(Yo.self, from: Data(#"{"user":{"id":"u","role":"member"},"device":{"id":"d"},"permissions":["house.read"]}"#.utf8))
        #expect(yo.device?.id == "d")
    }

    @Test func miContrasenaConLaActualODeLaFormaAntigua() async throws {
        func agente(_ extra: String, _ codigo: UInt16 = 204, _ detalle: String = "") throws -> FakeAgent {
            try FakeAgent { req in
                if case .hello = req { return [.hello(WireHello(version: ipcVersion))] }
                guard case .gatewayCall(let g) = req else { return [.refused(WireRefused(reason: "not here"))] }
                if g.op == .me {
                    return [.gatewayPart(WireGatewayPart(status: 200, text: #"{"user":{"id":"u","role":"member"}\#(extra)}"#, last: true))]
                }
                let bien = g.op == .myPassword && g.id == nil && g.body?.contains(#""current_password":"vieja""#) == true && g.body?.contains(#""new_password":"nueva-123""#) == true
                return [.gatewayPart(WireGatewayPart(status: bien ? codigo : 500, text: detalle, last: true))]
            }
        }
        func modelo(_ a: FakeAgent) async -> ModeloHogar {
            let m = ModeloHogar(await pasarela(a), esencial: [.yo])
            await m.cargar()
            return m
        }
        #expect(await modelo(try agente(#","permissions":[]"#)).viaContrasena == nil)
        #expect(await modelo(try agente(#","permissions":["people"],"features":["otra"]"#)).viaContrasena == .comoPersona)
        let nuevo = try agente(#","permissions":["people"],"features":["otra","own_password"]"#)
        let m = await modelo(nuevo)
        #expect(m.viaContrasena == .propia)
        #expect(await m.cambiarMiContrasena(actual: "vieja", nueva: "nueva-123") == nil)
        let mal = try agente(#","permissions":[],"features":["own_password"]"#, 403, #"{"detail":"invalid_current_password"}"#)
        #expect(await modelo(mal).cambiarMiContrasena(actual: "vieja", nueva: "nueva-123") == "Esa no es tu contraseña actual.")
        // A cut may come after the change: never told as not done.
        let corta = try FakeAgent { req in
            if case .hello = req { return [.hello(WireHello(version: ipcVersion))] }
            return [.gatewayFailed(WireGatewayFailed(reason: .offline))]
        }
        #expect(await modelo(corta).cambiarMiContrasena(actual: "vieja", nueva: "nueva-123")?.contains("no se sabe si") == true)
    }

    @Test func archivarYEliminarDondeSePuedeSinDarPorHechoUnCorte() async throws {
        func agente(_ features: String, corta: Bool = false) throws -> FakeAgent {
            try FakeAgent { req in
                if case .hello = req { return [.hello(WireHello(version: ipcVersion))] }
                guard case .gatewayCall(let g) = req else { return [.refused(WireRefused(reason: "not here"))] }
                if corta, g.op != .me { return [.gatewayFailed(WireGatewayFailed(reason: .offline))] }
                let (estado, texto): (UInt16, String) = switch (g.op, g.id) {
                case (.me, nil): (200, #"{"user":{"id":"u","role":"member"}\#(features)}"#)
                case (.archivedConversations, nil): (200, #"[{"id":"c-1","title":"Viaje","owner_user_id":"u","archived":true},{"id":"c-2","title":null,"owner_user_id":null}]"#)
                case (.conversationArchive, "c-3"?), (.conversationUnarchive, "c-1"?), (.conversationDelete, "c-2"?): (204, "")
                case (.conversationDelete, "c-5"?): (503, #"{"detail":"conversation_delete_unconfirmed"}"#)
                case (.conversationDelete, "c-6"?): (503, #"{"detail":"orchestrator_unavailable"}"#)
                default: (404, #"{"detail":"conversation_not_found"}"#)
                }
                return [.gatewayPart(WireGatewayPart(status: estado, text: texto, last: true))]
            }
        }
        func chat(_ id: String) -> WireSummary {
            WireSummary(id: id, title: id, private: true, last_turn_at: nil, running: false, group: nil, agent: nil, device: nil, deleting: false)
        }
        let viejo = Archivados()
        let sinNada = try agente("") // each one is kept: it stops listening when nobody holds it
        await viejo.mirar(await pasarela(sinNada))
        #expect(!viejo.disponible && !viejo.elimina)

        let nuevo = try agente(#","features":["conversation_archive","conversation_delete"]"#)
        let p = await pasarela(nuevo)
        let a = Archivados()
        await a.mirar(p)
        #expect(a.disponible && a.elimina && a.filas == nil)
        await a.cargar(p)
        #expect(a.filas?.map(\.id) == ["c-1", "c-2"] && a.filas?.map(\.private) == [true, false])
        #expect(await a.poner(chat("c-3"), archivado: true, p) == nil)
        #expect(await a.poner(chat("c-1"), archivado: false, p) == nil)
        #expect(a.filas?.map(\.id) == ["c-3", "c-2"])
        #expect(await a.poner(chat("c-9"), archivado: true, p) == "Ya no existe.")

        // Deleted, or already gone: out. Not known, or surely not: it stays, and each says which.
        for id in ["c-2", "c-9"] {
            await a.eliminar(id, nombre: id, p)
            #expect(a.avisos.isEmpty)
        }
        await a.eliminar("c-5", nombre: "Viaje", p)
        #expect(a.avisos.last?.titulo == "Eliminando «Viaje»" && a.avisos.last?.texto.contains("siga con ello") == true)
        await a.eliminar("c-6", nombre: "Viaje", p)
        #expect(a.avisos.last?.titulo == "No se ha eliminado «Viaje»" && a.avisos.last?.texto.contains("No se ha borrado nada") == true)
        #expect(a.avisos.count == 2, "none covers the one before")
        #expect(a.filas?.map(\.id) == ["c-3"] && a.eliminando.isEmpty)

        // A cut may come after the change; and what was on screen stays.
        let cortado = try agente("", corta: true)
        let corta = await pasarela(cortado)
        #expect(await a.poner(chat("c-2"), archivado: false, corta)?.contains("no se sabe si") == true)
        await a.eliminar("c-3", nombre: "Viaje", corta)
        #expect(a.avisos.last?.titulo == "No se sabe si se ha eliminado «Viaje»")
        await a.cargar(corta)
        #expect(a.filas?.map(\.id) == ["c-3"] && a.fallo != nil)
        withExtendedLifetime((sinNada, nuevo, cortado)) {}
    }

    private nonisolated final class Orden: @unchecked Sendable {
        private let lock = NSLock()
        private var pasos: [String] = []
        func apunta(_ p: String) { lock.withLock { pasos.append(p) } }
        var todo: [String] { lock.withLock { pasos } }
    }

    @Test func seEliminaDeUnoEnUnoYNoConOtraCuenta() async throws {
        let o = Orden()
        let ag = try FakeAgent(pausa: { req in
            guard case .gatewayCall(let g) = req else { return nil }
            o.apunta("pide \(g.id ?? "")")
            return .milliseconds(150)
        }) { req in
            if case .hello = req { return [.hello(WireHello(version: ipcVersion))] }
            guard case .gatewayCall(let g) = req else { return [.refused(WireRefused(reason: "not here"))] }
            o.apunta("contesta \(g.id ?? "")")
            return [.gatewayPart(WireGatewayPart(status: 204, text: "", last: true))]
        }
        let p = await pasarela(ag), a = Archivados()
        let uno = Task { await a.eliminar("a", nombre: "a", p) }
        await Task.yield()
        let dos = Task { await a.eliminar("b", nombre: "b", p) }
        await uno.value
        await dos.value
        #expect(o.todo == ["pide a", "contesta a", "pide b", "contesta b"])
        let tres = Task { await a.eliminar("c", nombre: "c", p) }
        await Task.yield()
        let cuatro = Task { await a.eliminar("d", nombre: "d", p) }
        await Task.yield()
        a.cerrar()
        await tres.value
        await cuatro.value
        #expect(!o.todo.contains("pide d"))
        withExtendedLifetime(ag) {}
    }

    @Test func losArchivadosSeRelenMientrasUnoSeElimina() async throws {
        let o = Orden()
        let ag = try FakeAgent { req in
            if case .hello = req { return [.hello(WireHello(version: ipcVersion))] }
            o.apunta("lee")
            let texto = o.todo.count == 1 ? #"[{"id":"c-1","title":"Viaje","deleting":true}]"# : "[]"
            return [.gatewayPart(WireGatewayPart(status: 200, text: texto, last: true))]
        }
        let a = Archivados()
        await a.seguir(await pasarela(ag))
        #expect(a.filas?.isEmpty == true && o.todo.count == 2)
        withExtendedLifetime(ag) {}
    }

    @Test func laActividadVaPorPaginas() async throws {
        let a = try FakeAgent { req in
            if case .hello = req { return [.hello(WireHello(version: ipcVersion))] }
            guard case .gatewayCall(let g) = req, g.op == .toolCalls else { return [.refused(WireRefused(reason: "not here"))] }
            let filas = (1..<(g.id.flatMap(Int.init) ?? 41)).reversed().prefix(30)
                .map { #"{"id":\#($0),"at":"2026-12-27T10:00:00Z","tool":"tv.play","outcome":"ok","ms":9,"device":null,"user":{"name":"Leo"}}"# }
            return [.gatewayPart(WireGatewayPart(status: 200, text: "[\(filas.joined(separator: ","))]", last: true))]
        }
        let r = ActividadHerramientas(await pasarela(a))
        await r.leer()
        #expect(r.filas?.map(\.id) == Array((11...40).reversed()) && r.hayMas)
        #expect(r.filas?.first?.donde == "Un dispositivo que ya no está, para Leo")
        await r.leer()
        #expect(r.filas?.map(\.id) == Array((1...40).reversed()) && !r.hayMas)
    }

    /// The key changed but its answer was lost: said, and never rotated again by itself.
    @Test func rotarSinRespuestaSeRelee() async throws {
        let a = try FakeAgent(Codigos().responder())
        let m = ModeloHogar(await pasarela(a), esencial: [.aparatos])
        await m.cargar()
        let r = await m.rotar(try #require(m.aparato("d")))
        guard case .failure(let f) = r else { Issue.record("hay clave"); return }
        #expect(f.texto.hasPrefix("La clave sí cambió") && m.aparato("d")?.key_fp == "bbbb")
    }
}
