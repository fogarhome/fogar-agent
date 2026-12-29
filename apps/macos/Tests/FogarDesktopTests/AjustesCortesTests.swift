import FogarWire
import Foundation
import Testing
@testable import FogarDesktop

/// A gateway that loses answers: what was sent may have been done.
private nonisolated final class Cortes: @unchecked Sendable {
    private let candado = NSLock()
    private var cola: [WireGatewayOp: [String?]] = [:]

    /// The bodies of each operation, in order (the last one stays); nil is a cut.
    init(_ c: [WireGatewayOp: [String?]]) { cola = c }

    func responder() -> @Sendable (WireRequest) -> [WireResponse] {
        { [self] req in
            if case .hello = req { return [.hello(WireHello(version: ipcVersion))] }
            guard case .gatewayCall(let g) = req else { return [.refused(WireRefused(reason: "not here"))] }
            let r: String?? = candado.withLock {
                guard let q = cola[g.op], let primero = q.first else { return .none }
                if q.count > 1 { cola[g.op] = Array(q.dropFirst()) }
                return .some(primero)
            }
            return switch r {
            case .none: [.gatewayPart(WireGatewayPart(status: 403, text: "{}", last: true))]
            case .some(nil): [.gatewayFailed(WireGatewayFailed(reason: .offline))]
            case .some(let t?): [.gatewayPart(WireGatewayPart(status: 200, text: t, last: true))]
            }
        }
    }
}

private nonisolated final class Cuenta: @unchecked Sendable {
    private let candado = NSLock()
    private var n = 0
    var va: Int { candado.withLock { n } }
    func sube() -> Int { candado.withLock { n += 1; return n } }
}

@Suite struct AjustesCortesTests {
    private func pasarela(_ a: FakeAgent) async -> Pasarela {
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: a.path) { try? await Task.sleep(for: .milliseconds(20)) }
        return Pasarela(socketPath: a.path, verificacion: .rutaYUsuario)
    }

    private nonisolated final class Casa: @unchecked Sendable { var terminos = ["Joaquín"]; var corta = false }

    /// The home's words: a cut after saving is not told as a failure, and a repeated rule says why.
    @Test func elVocabularioDelHogarSobreviveAUnCorte() async throws {
        let c = Casa()
        let a = try FakeAgent { req in
            if case .hello = req { return [.hello(WireHello(version: ipcVersion))] }
            guard case .gatewayCall(let g) = req else { return [.refused(WireRefused(reason: "not here"))] }
            func va(_ s: UInt16, _ t: String) -> [WireResponse] { [.gatewayPart(WireGatewayPart(status: s, text: t, last: true))] }
            switch g.op {
            case .me: return va(200, #"{"user":{"id":"u"},"home":{"id":"h1"}}"#)
            case .homeTerms: return va(g.id == "h1" ? 200 : 404, "[" + c.terminos.enumerated().map { #"{"id":\#($0),"term":"\#($1)","source":"learned"}"# }.joined(separator: ",") + #",{"id":"raro"}]"#)
            case .homeRules: return va(200, "[]")
            case .homeTermAdd:
                c.terminos.append("Zigbee")
                return c.corta ? [.gatewayFailed(WireGatewayFailed(reason: .offline))] : va(201, "{}")
            case .homeRuleAdd: return va(409, #"{"detail":"rule_exists"}"#)
            case .homeTermDelete: return va(g.sub == "0" ? 204 : 500, "")
            default: return va(404, "{}")
            }
        }
        let v = VocabularioHogar(await pasarela(a), cuenta: 1)
        await v.cargar()
        #expect(v.estado == .listo && v.palabras.map(\.term) == ["Joaquín"] && v.palabras[0].learned)
        c.corta = true
        #expect(await v.anadirPalabra(" Zigbee ") == nil)
        #expect(v.palabras.map(\.term) == ["Joaquín", "Zigbee"])
        #expect(await v.anadirRegla(oido: "a", escrito: "b")?.hasPrefix("Ya hay una corrección") == true)
        await v.borrar(v.palabras[1])
        #expect(v.aviso?.id == 1 && v.palabras.count == 2)
        await v.borrar(v.palabras[0])
        #expect(v.palabras.map(\.term) == ["Zigbee"] && v.aviso == nil)
    }

    /// Read while open and once closed, again after a failure, and then no more.
    @Test func losTurnosSeReleenHastaElFinal() async throws {
        let n = Cuenta()
        let a = try FakeAgent { req in
            if case .hello = req { return [.hello(WireHello(version: ipcVersion))] }
            let i = n.sube()
            if i == 2 || i == 4 { return [.gatewayFailed(WireGatewayFailed(reason: .offline))] }
            return [.gatewayPart(WireGatewayPart(status: 200, text: #"{"turn_count":1,"events":[{"stage":"llm_start","ts_ms":0,"turn":1},{"stage":"tts_done","ts_ms":\#(i),"turn":1}]}"#, last: true))]
        }
        let l = LecturaSesion(await pasarela(a), id: "s")
        let viva = Task { await l.seguir(viva: true, cada: .milliseconds(100)) }
        #expect(await esperar { l.detalle?.turnos.first?.total == 3 && l.fallo == nil })
        viva.cancel()
        await viva.value
        await l.seguir(viva: false, cada: .milliseconds(20)) // ends by itself
        let fin = n.va
        #expect(l.detalle?.turnos.first?.total == Double(fin) && fin >= 5 && l.fallo == nil)
        await l.seguir(viva: false)
        #expect(n.va == fin)
    }

    /// An id nobody knew asks for the devices once, and only then is it said to be gone.
    @Test func unAparatoDesconocidoSeBuscaUnaVez() async throws {
        let n = Cuenta()
        let a = try FakeAgent { req in
            if case .hello = req { return [.hello(WireHello(version: ipcVersion))] }
            func ap(_ id: String) -> String { #"{"id":"\#(id)","name":"N\#(id)","key_fp":"x","is_active":true}"# }
            return switch n.sube() {
            case 1: [.gatewayPart(WireGatewayPart(status: 200, text: "[\(ap("a"))]", last: true))]
            case 2: [.gatewayPart(WireGatewayPart(status: 200, text: "[\(ap("a")),\(ap("b")),{}]", last: true))]
            default: [.gatewayFailed(WireGatewayFailed(reason: .offline))]
            }
        }
        let m = NombresAparatos(await pasarela(a))
        await m.buscar(["a", "x"])
        #expect(m.aparatos?["a"]?.name == "Na" && m.borrados == ["x"])
        await m.buscar(["a", "x"])
        #expect(n.va == 1)
        await m.buscar(["b", "y"]) // one of the rows could not be read: maybe that one
        #expect(m.aparatos?["b"] != nil && m.borrados == ["x"] && n.va == 2)
        await m.buscar(["z"])
        #expect(m.aparatos?["b"] != nil && m.borrados == ["x"] && n.va == 3)
    }

    /// A read that began before a delete does not bring the row back, and what was added stays
    /// though the read after it fails.
    @Test func elVocabularioDelHogarNoVuelveAtras() async throws {
        let n = Cuenta()
        let a = try FakeAgent(pausa: { if case .gatewayCall(let g) = $0, g.op == .homeRules, n.va == 1 { .milliseconds(600) } else { nil } }) { req in
            if case .hello = req { return [.hello(WireHello(version: ipcVersion))] }
            guard case .gatewayCall(let g) = req else { return [.refused(WireRefused(reason: "not here"))] }
            func va(_ s: UInt16, _ t: String) -> [WireResponse] { [.gatewayPart(WireGatewayPart(status: s, text: t, last: true))] }
            switch g.op {
            case .me: return va(200, #"{"home":{"id":"h1"}}"#)
            case .homeTerms: return n.va < 2 ? va(200, #"[{"id":1,"term":"Uno"},{"id":2,"term":"Dos"}]"#) : [.gatewayFailed(WireGatewayFailed(reason: .offline))]
            case .homeRules: return va(200, "[]")
            case .homeTermAdd: return va(201, #"{"id":3,"term":"Tres","source":"manual"}"#)
            default: return va(204, "")
            }
        }
        let v = VocabularioHogar(await pasarela(a), cuenta: 1)
        await v.cargar()
        _ = n.sube()
        async let relectura: Void = v.cargar()
        try await Task.sleep(for: .milliseconds(250)) // the words are read, the corrections on their way
        await v.borrar(v.palabras[0])
        #expect(v.palabras.map(\.term) == ["Dos"])
        await relectura
        #expect(v.palabras.map(\.term) == ["Dos"])
        _ = n.sube()
        #expect(await v.anadirPalabra("Tres") == nil)
        #expect(v.palabras.map(\.term) == ["Dos", "Tres"])
    }

    @Test func soloEsInciertoLoQuePudoSalir() {
        #expect([FalloPasarela.sinRespuesta, .sinConexion, .ilegible].allSatisfy { $0.incierta })
        #expect(![FalloPasarela.sinProteger, .sinAgente, .ocupado, .rechazado(500, codigo: nil)].contains { $0.incierta })
        #expect(FalloPasarela.rechazado(502, codigo: nil).quizaHecho && !FalloPasarela.rechazado(502, codigo: "orchestrator_error").quizaHecho)
    }

    /// With the account unknown the page and its draft stay; General only when it is known, or signed out.
    @Test func laPaginaEsperaALaCuenta() {
        #expect(ApartadoAjustes.voz.mostrado(permisos: nil, sinSesion: false) == .voz)
        #expect(ApartadoAjustes.voz.mostrado(permisos: ["settings"], sinSesion: false) == .voz)
        #expect(ApartadoAjustes.voz.mostrado(permisos: ["chat"], sinSesion: false) == .general)
        #expect(ApartadoAjustes.voz.mostrado(permisos: nil, sinSesion: true) == .general)
        #expect(ApartadoAjustes.dictado.mostrado(permisos: nil, sinSesion: true) == .dictado)
        #expect(AgentLink.duena(.notRunning) == nil)
        #expect(AgentLink.duena(.live(TextosDeServicios.status(phase: .notPaired))) == "")
    }

    @Test func lasFlechasNoSalenDeLaLista() {
        let v = ApartadoAjustes.visibles { _ in false }
        #expect(ApartadoAjustes.vecino(de: .dispositivos, 1, en: v) == .general) // over a heading
        #expect(ApartadoAjustes.vecino(de: .cuenta, -1, en: v) == nil && ApartadoAjustes.vecino(de: .conexion, 1, en: v) == nil)
    }

    @Test func loQueFallaSePreguntaMenos() {
        #expect([0, 1, 2, 9].map { Pasarela.espera(fallos: $0) } == [.seconds(2), .seconds(4), .seconds(8), .seconds(60)])
    }

    @Test func vacioNoEsNoHay() async throws {
        let a = try FakeAgent(Cortes([.devices: [nil, "[]"]]).responder())
        let m = ModeloHogar(await pasarela(a), esencial: [])
        await m.releer([.aparatos, .agentes])
        #expect(m.sinLeer[.aparatos] == .sinConexion && !m.sinPermiso(.aparatos) && m.sinPermiso(.agentes))
        #expect(m.motivo(.sinConexion).contains("no se sabe"))
        await m.releer([.aparatos])
        #expect(m.sinLeer[.aparatos] == nil && m.motivo(.sinConexion).contains("no está hecho"))
        #expect(m.motivo(.sinConexion, leido: false).contains("no se sabe"))
        #expect(m.motivo(.sinProteger) == FalloPasarela.sinProteger.texto)
    }

    /// A 5xx or a 429 read nothing; only a 403 is no news.
    @Test func unaRelecturaRechazadaNoDiceComoQuedo() async throws {
        for (estado, seSabe) in [(500, false), (429, false), (403, true)] as [(UInt16, Bool)] {
            let a = try FakeAgent { req in
                if case .hello = req { return [.hello(WireHello(version: ipcVersion))] }
                return [.gatewayPart(WireGatewayPart(status: estado, text: "{}", last: true))]
            }
            let m = ModeloHogar(await pasarela(a), esencial: [])
            await m.releer([.aparatos])
            #expect(m.motivo(.sinRespuesta).contains("no se sabe") != seSabe, "\(estado)")
        }
    }

    /// Pressed twice, or a permission changed and then Esc: neither takes the code for cancelled.
    @Test func anularDosVecesALaVezNoLoDaPorAnulado() async throws {
        let abierto = #"{"id":"p","state":"open","code":"000001"}"#
        for cambia in [false, true] {
            let a = try FakeAgent(Cortes([.pairingOpen: [abierto], .pairingCancel: [nil], .pairing: [abierto]]).responder())
            let m = ModeloCodigo(await pasarela(a))
            await m.abrir()
            async let uno: Void = cambia ? m.cambiar(PermisosCodigo(controlar: true)) : m.cerrar()
            while m.estado == .abierto { await Task.yield() }
            #expect(m.estado == .abriendo && m.anulando == !cambia) // still on its way
            await m.cerrar()
            await uno
            guard case .fallo = m.estado else { Issue.record("\(m.estado)"); return }
            #expect(!m.anulando)
        }
    }

    /// Back after a cut, but still with what was saved waiting: it is not in use.
    @Test func volverNoEsUsarLoGuardado() async throws {
        func voz(_ espera: Bool) -> String { #"{"stt":{"provider":"off"},"tts":{"provider":"off"},"pending_restart":\#(espera),"etag":"e"}"# }
        for (lecturas, vuelve) in [([voz(true), nil, voz(true)], false), ([voz(true), nil, voz(true), voz(false)], true)] {
            let a = try FakeAgent(Cortes([.voice: lecturas, .systemRestart: ["{}"]]).responder())
            let v = VozHogar(await pasarela(a), pausaReinicio: .milliseconds(1))
            await v.cargar()
            await v.reiniciar()
            #expect((v.aviso == VozHogar.vuelto) == vuelve && (v.error == nil) == vuelve)
        }
    }

    /// The gateway answers 403 `owner_only` to an administrator there; the home's own are not the owner's.
    @Test func loDeUnDuenoSoloLoCambiaEl() async throws {
        for (rol, suyo) in [("admin", true), ("owner", false)] {
            let a = try FakeAgent(Cortes([
                .me: [#"{"user":{"id":"yo","username":"yo","display_name":"Yo","role":"\#(rol)"}}"#],
                .users: [#"[{"id":"otra","username":"ana","display_name":"Ana","role":"owner","is_active":true}]"#],
                .devices: [#"[{"id":"d","name":"Portátil","key_fp":"aaaa","is_active":true,"user_id":"otra"},{"id":"e","name":"Altavoz","key_fp":"bbbb","is_active":true}]"#],
            ]).responder())
            let m = ModeloHogar(await pasarela(a), esencial: [])
            await m.releer([.yo, .personas, .aparatos])
            let d = try #require(m.aparato("d")), e = try #require(m.aparato("e"))
            #expect((m.soloSuyo(d)?.display_name == "Ana") == suyo && m.soloSuyo(e) == nil)
            func dice(_ de: String?, _ elegida: Bool) -> String { m.quienOfrece(FamiliaHogar(family: "tv", device_id: de, assigned: elegida), desde: d) }
            #expect(dice("e", true).contains("«Altavoz»") && dice("x", true).contains("otro dispositivo"))
            #expect(dice("d", true).contains("a mano") && dice("d", false).contains("el primero") && dice(nil, false).contains("Ningún"))
        }
    }

    /// OpenClaw takes its time: the page is there meanwhile, and its line comes later.
    @Test func dondeEjecutaNoHaceEsperar() async throws {
        let a = try FakeAgent(pausa: { if case .gatewayCall(let g) = $0, g.op == .orchestratorAgents { .seconds(1) } else { nil } },
                              Cortes([.orchestratorAgents: [#"{"agents":[{"agent":"main","terminal":"server","files":"server"}]}"#]]).responder())
        let m = ModeloHogar(await pasarela(a), esencial: [], extra: [.hogar, .ejecucion])
        async let todo: Void = m.cargar()
        for _ in 0..<500 where m.carga != .lista { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(m.carga == .lista && m.ejecucion.isEmpty)
        await todo
        #expect(m.ejecucion.map(\.agent) == ["main"])
    }

    /// Cut half way, but gone from the list: done.
    @Test func quitarConLaConexionCortada() async throws {
        let a = try FakeAgent(Cortes([.devices: [#"[{"id":"d","name":"Altavoz","key_fp":"aaaa","is_active":true}]"#, "[]"], .deviceDelete: [nil]]).responder())
        let m = ModeloHogar(await pasarela(a), esencial: [.aparatos])
        await m.cargar()
        #expect(m.aparato("d") != nil)
        let f = await m.quitar(.deviceDelete, id: "d", releer: [.aparatos]) { m.aparato("d") != nil }
        #expect(f == nil)
    }

    @Test func unCodigoSinConfirmarNoEstaAnulado() async throws {
        let abierto = #"{"id":"p","state":"open","code":"000001"}"#
        let a = try FakeAgent(Cortes([.pairingOpen: [abierto], .pairingCancel: [nil, nil, "{}"],
                                      .pairing: [nil, abierto]]).responder())
        let m = ModeloCodigo(await pasarela(a))
        await m.abrir()
        // Neither the cut nor «still open» opens another one or says «anulado».
        for _ in 0..<2 {
            await m.cerrar()
            guard case .fallo = m.estado else { Issue.record("\(m.estado)"); return }
            #expect(m.codigo == nil)
        }
        await m.cerrar()
        #expect(m.estado == .anulado)
    }

    @Test func laHoraElegidaSobreviveAReleer() async throws {
        let a = try FakeAgent(Cortes([.home: [#"{"timezone":"Europe/Madrid"}"#, #"{"timezone":"Europe/Paris"}"#, #"{"timezone":"Asia/Tokyo"}"#],
                                      .homeUpdate: [nil]]).responder())
        let h = HoraHogar(await pasarela(a))
        await h.cargar()
        h.elegida = "Asia/Tokyo"
        await h.cargar()
        #expect(h.elegida == "Asia/Tokyo" && h.guardada == "Europe/Paris" && h.hayCambios)
        // Cut, and saved all the same.
        await h.guardar()
        #expect(h.hecho && h.error == nil && !h.hayCambios)
    }

    /// No reading tells whether a key arrived.
    @Test func unaClaveSinRespuestaNoSeDaPorGuardada() async throws {
        func voz(_ etag: String, _ pausa: Int) -> String {
            #"{"stt":{"provider":"fogar","url":"h:1","token_set":true},"tts":{"provider":"off"},"stt_endpointing_ms":\#(pausa),"etag":"\#(etag)"}"#
        }
        for conClave in [true, false] {
            let a = try FakeAgent(Cortes([.voice: [voz("e1", 800), voz("e2", 500)], .voiceUpdate: [nil]]).responder())
            let v = VozHogar(await pasarela(a))
            await v.cargar()
            v.form?.pausa = "500"
            if conClave { v.form?.sttClave = "inventada" }
            await v.guardar()
            #expect((v.aviso == "Guardado.") == !conClave && (v.error != nil) == conClave)
            #expect(v.form?.sttClave == "")
        }
        // Somebody else's change under this one's: the key is still told.
        let c = try FakeAgent(Cortes([.voice: [voz("e1", 800), voz("e2", 700)], .voiceUpdate: [nil]]).responder())
        let w = VozHogar(await pasarela(c))
        await w.cargar()
        w.form?.pausa = "500"
        w.form?.sttClave = "inventada"
        await w.guardar()
        #expect(w.hayCambios && w.error?.contains("la clave") == true)
        // Nothing changed there: not saved, and what was typed stays.
        let b = try FakeAgent(Cortes([.voice: [voz("e1", 800)], .voiceUpdate: [nil]]).responder())
        let v = VozHogar(await pasarela(b))
        await v.cargar()
        v.form?.sttClave = "inventada"
        await v.guardar()
        #expect(v.error?.contains("no se ha guardado") == true && v.form?.sttClave == "inventada")
    }
}
