import FogarWire
import Foundation
import SwiftUI
import Testing
@testable import FogarDesktop

/// Ajustes › Voz: what a save really sends, and what stops it.
@Suite struct VozDelHogar {
    static func config(stt: String = "fogar", etag: String = #""e1""#, voz: String = "ana", token: Bool = true, pausa: Int = 800) throws -> ConfigVoz {
        try JSONDecoder().decode(ConfigVoz.self, from: Data("""
        {"stt":{"provider":"\(stt)","url":"127.0.0.1:8003","token_set":\(token),"partials":false},
         "tts":{"provider":"fogar","url":"127.0.0.1:8005","token_set":\(token)},
         "stt_fallback":"off","stt_endpointing_ms":\(pausa),"elevenlabs":{"api_key_set":false,"tts_voice":"\(voz)"},
         "pending_restart":false,"etag":\(etag),"nuevo":1}
        """.utf8))
    }

    private func json(_ d: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: d, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    }

    @Test func soloVaLoQueCambia() throws {
        let c = try Self.config()
        var f = FormVoz(c)
        #expect(f.cambios(c).isEmpty)
        f.sttUrl = " 127.0.0.1:8003 " // the same address
        #expect(f.cambios(c).isEmpty)
        f.pausa = "0"
        f.subtitulos = true
        #expect(try json(f.cambios(c)) == #"{"stt_endpointing_ms":0,"transcriber_partials":true}"#)
        f = FormVoz(c)
        f.ttsClave = " nueva\n"
        #expect(try json(f.cambios(c)) == #"{"tts":{"provider":"fogar","token":"nueva"}}"#)
        // Off: what only its service had goes with it.
        f = FormVoz(c)
        f.stt = "off"
        f.reserva = true
        f.pausa = "500"
        #expect(try json(f.cambios(c)) == #"{"stt":{"provider":"off"}}"#)
        #expect(f.apaga(c).stt && !f.apaga(c).tts)
        #expect(!f.apaga(try Self.config(stt: "off")).stt) // it already was
    }

    @Test func unaDireccionNuevaVaConSuClave() throws {
        let c = try Self.config()
        var f = FormVoz(c)
        f.sttUrl = "127.0.0.1:9000"
        #expect(f.problemas(c)[.sttClave] != nil)
        f.sttClave = "x"
        #expect(f.problemas(c).isEmpty)
        #expect(try json(f.cambios(c)) == #"{"stt":{"provider":"fogar","token":"x","url":"127.0.0.1:9000"}}"#)
        // A service without a key can move too, and says so.
        let sin = try Self.config(token: false)
        f = FormVoz(sin)
        f.sttUrl = "127.0.0.1:9000"
        #expect(f.problemas(sin).isEmpty)
        #expect(try json(f.cambios(sin)) == #"{"stt":{"provider":"fogar","token":"","url":"127.0.0.1:9000"}}"#)
        f.sttUrl = "http://127.0.0.1"
        #expect(f.problemas(sin)[.sttUrl] != nil)
    }

    @Test func laPausaEsCeroODeDoscientosADiezMil() throws {
        let c = try Self.config()
        for (t, vale) in [("0", true), ("200", true), ("10000", true), ("199", false), ("10001", false), ("", false), ("1,5", false)] {
            var f = FormVoz(c)
            f.pausa = t
            #expect((f.problemas(c)[.pausa] == nil) == vale, "\(t)")
        }
    }

    @Test func comprobarSiempreMiraLosDos() throws {
        let c = try Self.config()
        #expect(try json(FormVoz(c).comprobacion(c)) == #"{"stt":{"provider":"fogar"},"tts":{"provider":"fogar"}}"#)
        var f = FormVoz(c)
        f.tts = "off"
        f.sttClave = "x"
        #expect(try json(f.comprobacion(c)) == #"{"stt":{"provider":"fogar","token":"x"},"tts":{"provider":"off"}}"#)
    }

    /// Somebody else saved first: theirs stays, and what this person typed stays on top.
    @Test func loEscritoSobreviveAOtroGuardado() throws {
        let antes = try Self.config(), nueva = try Self.config(etag: #""e2""#, voz: "eva", pausa: 400)
        var f = FormVoz(antes)
        f.subtitulos = true
        f.elevenClave = "k"
        let g = f.sobre(nueva, antes: antes)
        #expect(g.subtitulos && g.elevenClave == "k" && g.elevenVoz == "eva" && g.pausa == "400")
        #expect(try json(g.cambios(nueva)) == #"{"elevenlabs":{"api_key":"k"},"transcriber_partials":true}"#)
    }

    @Test func sinArchivoNoHayEtag() throws {
        #expect(try Self.config(etag: "null").etag == nil)
    }

    @Test func cadaRechazoTieneSuTexto() {
        let sinNada = FalloPasarela.rechazado(400, codigo: nil).texto
        for c in ["owner_required", "insecure_transport", "config_changed", "config_file_missing", "config_invalid", "write_failed",
                  "audit_unavailable", "rate_limited", "restart_unsupported", "restart_in_progress"] {
            let t = Textos.voz(.rechazado(400, codigo: c))
            #expect(t != sinNada && !t.contains("_"), "\(c)")
        }
        #expect(Textos.voz(.sinConexion) == FalloPasarela.sinConexion.texto)
        // The gateway's sentence only where this app has none.
        #expect(Textos.resultadoVoz(ParteVoz(part: "stt", ok: false, reason: "unreachable", detail: "x")) == "No responde.")
        #expect(Textos.resultadoVoz(ParteVoz(part: "stt", ok: false, reason: "otro", detail: "Lo que dice.")) == "Lo que dice.")
    }
}

@Suite struct OrquestadorDelHogar {
    private func leer<T: Decodable>(_ t: T.Type, _ s: String) throws -> T { try JSONDecoder().decode(t, from: Data(s.utf8)) }

    @Test func dondeEjecuta() {
        #expect(Textos.ejecuta(AgenteEjecuta(agent: "a", terminal: "server", files: "server")) == "Directamente en el servidor")
        #expect(Textos.ejecuta(AgenteEjecuta(agent: "a", terminal: "none", files: "server")) == "Sin terminal, pero abre archivos del servidor")
        #expect(Textos.ejecuta(AgenteEjecuta(agent: "a", terminal: "luna", files: nil)) == "No se sabe")
    }

    @Test func elAislamientoMezclaPalabrasYSiONo() throws {
        let a = try leer(Aislamiento.self, """
        {"settings":[{"key":"tools.sessions.visibility","current":"all","proposed":"self"},
                     {"key":"tools.agentToAgent.enabled","current":false,"proposed":false},
                     {"key":"tools.elevated.enabled","current":null,"proposed":false}],"applied":true}
        """)
        #expect(a.settings.map(Textos.estadoAislamiento) == ["Abierto", "Cerrado", "Sin cerrar"])
        #expect(!a.cerrado)
    }

    @Test func elPermisoSoloSeAceptaParaLaVersionQueLoPidio() throws {
        func p(_ instalada: String, _ motivo: String) throws -> PluginFogar {
            try leer(PluginFogar.self, """
            {"installed":"\(instalada)","latest":"1.5.0","job":{"version":"1.5.0","status":"failed","reason":"\(motivo)","consent":{"tools":["fogar_x"],"other":[]}}}
            """)
        }
        #expect(try p("1.4.0", "consent_required").porAceptar?.version == "1.5.0")
        #expect(try p("1.5.0", "consent_required").porAceptar == nil) // installed since
        #expect(try p("1.4.0", "install_failed").porAceptar == nil)
    }

    /// What is copied into a terminal never carries anything but a version.
    /// Whatever was read before, without the gateway nobody knows.
    @Test func sinConexionNoDiceConectado() async {
        let o = Orquestador(Pasarela(socketPath: "/tmp/no-hay/agent.sock", verificacion: .rutaYUsuario))
        #expect(o.estado(vivo: .up, conectado: true) == .up)
        #expect(o.estado(vivo: .up, conectado: false) == nil)
        await o.leerOpenClaw()
        #expect(o.incomunicado && o.estado(vivo: .up, conectado: true) == nil)
    }

    @Test func laOrdenAManoNoLlevaTextoDeFuera() throws {
        #expect(try leer(PluginFogar.self, #"{"latest":"1.5.0"}"#).paraInstalarAMano == "1.5.0")
        #expect(try leer(PluginFogar.self, #"{"latest":"1.5.0; rm -rf ~"}"#).paraInstalarAMano == nil)
        #expect(Textos.pasosPlugin("1.5.0").contains("npm-pack:./fogarhome-openclaw-plugin-fogar-1.5.0.tgz"))
    }

    @Test func comoVaLaInstalacion() throws {
        func t(_ estado: String, _ motivo: String? = nil) -> String {
            Textos.instalacion(.init(version: "1.5.0", status: estado, reason: motivo, consent: nil))
        }
        #expect(t("installing").hasPrefix("Instalando la 1.5.0…"))
        #expect(t("done") == "Instalada la 1.5.0.")
        #expect(t("failed", "checksum_mismatch").hasPrefix("La 1.5.0 no se ha instalado."))
        #expect(!t("failed", "algo_nuevo").contains("algo_nuevo"))
    }

    @Test func lasFechasComoSeDicen() throws {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = try #require(TimeZone(identifier: "Europe/Madrid"))
        let ahora = try #require(Textos.fecha("2026-12-27T12:00:00Z"))
        for (iso, dicho) in [("2026-12-27T08:12:00.123456+00:00", "hoy, 9:12"), ("2026-12-26T22:10:00Z", "ayer, 23:10"),
                             ("2026-12-20T08:00:00Z", "20 de diciembre, 9:00")] {
            let d = try #require(Textos.fecha(iso))
            #expect(Textos.cuando(d, ahora: ahora, calendario: c) == dicho)
        }
    }
}

/// Conexión's headline, and the watch's own data.
@Suite struct ConexionDelMac {
    private static let cuenta = WireAccount(display_name: "Ana", username: "ana", role: "member", home: "Casa", admin: false,
                                            permissions: ["house.view", "house.control"])

    private func t(tts: WireService = .up, stt: WireService = .up, openclaw: WireService = .up, voz: Comprobacion.Voz? = nil,
                   casa: String? = "ready", fase: WirePhase = .ready) -> Textos.Titular {
        Textos.conexion(.live(TextosDeServicios.status(tts: tts, transcriber: stt, orchestrator: openclaw, account: Self.cuenta, phase: fase)),
                        retirado: false, voz: voz, casa: casa)
    }

    @Test func unCorteDiceCuandoYCuanto() throws {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = try #require(TimeZone(identifier: "Europe/Madrid"))
        let ahora = try #require(Textos.fecha("2026-12-26T09:00:00Z")), at = 1_766_700_600_000 + 365 * 86_400_000
        func t(_ horas: Int, _ secs: Int) -> String { Textos.corte(WireOutage(at_ms: at - horas * 3_600_000, secs: secs), ahora: ahora, calendario: c) }
        #expect(t(0, 240) == "ayer, 23:10 · 4 min" && t(-8, 119) == "hoy, 7:10 · 1 min")
        #expect(t(24, 3600) == "24 de diciembre, 23:10 · 1 h" && t(24, 4500) == "24 de diciembre, 23:10 · 1 h 15 min")
    }

    @Test func soloPrometeLoQueSeSabe() {
        #expect(t().titulo == "Todo funciona")
        #expect(t().sub == "Puedes escribir, dictar, escuchar y manejar la casa.")
        #expect(t(tts: .unknown, casa: nil).sub == "Puedes escribir y dictar.")
        #expect(t(casa: "disconnected").titulo == "Todo funciona") // it may never have had one
        // OpenClaw or a service not known: what is known, and no alarm.
        #expect(t(openclaw: .unknown).titulo == "Conectado a green-house" && t(openclaw: .unknown).tono == .ok)
        #expect(t(openclaw: .unknown).sub == t().sub && t(tts: .unknown).titulo == "Conectado a green-house")
    }

    /// The live state wins both ways over the one read when the page opened.
    @Test func laCasaVivaMandaEnLosDosSentidos() throws {
        func casa(_ ha: String, leido: String?) throws -> String? {
            let e = try #require(EstadoSistema.leer("{\"home_assistant\":\(ha)}"))
            #expect(e.home_assistant != nil)
            return Textos.estadoCasa(vivo: e.home_assistant, leido: leido)
        }
        #expect(try casa(#"{"connected":true,"tunnel":{"status":"unavailable"}}"#, leido: "ready") == "unavailable")
        #expect(try casa(#"{"connected":true,"tunnel":{"status":"ready"}}"#, leido: "unavailable") == "ready")
        #expect(try casa(#"{"connected":false}"#, leido: "ready") == "disconnected")
        #expect(try casa(#"{"connected":true}"#, leido: "disconnected") == "syncing")
        #expect(try casa(#"{"connected":true,"tunnel":7}"#, leido: "ready") == "ready")
        #expect(Textos.estadoCasa(vivo: nil, leido: "ready") == "ready" && Textos.estadoCasa(vivo: nil, leido: nil) == nil)
    }

    /// An agent that restarts does not close the sessions; another account, or the permission gone, does.
    @Test func deSesionesSoloSaleOtraCuenta() {
        func s(_ permisos: [String]?, fase: WirePhase = .ready) -> AgentState {
            .live(TextosDeServicios.status(account: permisos.map { WireAccount(display_name: "Ana", username: "ana", role: "member", home: "Casa", admin: false, permissions: $0) }, phase: fase))
        }
        let ana = AgentLink.duena(s(["status"]))
        #expect(ana != nil && AjustesConexion.sigueEnSesiones(s(["status"]), de: ana))
        #expect(AjustesConexion.sigueEnSesiones(.notRunning, de: ana) && AjustesConexion.sigueEnSesiones(s(nil, fase: .connecting), de: ana))
        #expect(!AjustesConexion.sigueEnSesiones(s(["chat"]), de: ana) && !AjustesConexion.sigueEnSesiones(s(["status"]), de: "otra"))
        #expect(!AjustesConexion.sigueEnSesiones(s(nil, fase: .notPaired), de: ana))
    }

    @Test func nadieConectadoSoloSiSeSabe() {
        #expect(Textos.sinConectados(0).hasPrefix("Nadie conectado") && !Textos.sinConectados(nil).contains("Nadie") && !Textos.sinConectados(2).contains("Nadie"))
    }

    @Test func diceQueFallaYQueSePuedeHacer() {
        #expect(t(tts: .down).titulo == "La voz de green-house no responde")
        #expect(t(tts: .down, casa: nil).sub == "Puedes escribir y dictar. No podrás escuchar las respuestas hasta que vuelva.")
        #expect(t(tts: .down, stt: .down).titulo == "La transcripción y la voz de green-house no responden")
        #expect(t(openclaw: .down).titulo == "OpenClaw no responde")
        #expect(t(casa: "auth_invalid").titulo == "Home Assistant no responde")
        #expect(t(tts: .degraded).titulo == "La voz va con problemas")
        #expect(t(fase: .reconnecting).titulo == "Sin conexión con green-house")
    }

    /// The agent only sees that it does not answer; off is not a failure.
    @Test func apagadoNoEsAveria() {
        let fuera = Comprobacion.Voz(stt: .init(provider: "fogar"), tts: .init(provider: "off"))
        #expect(t(tts: .down, voz: fuera).titulo == "La voz de Fogar está apagada")
        #expect(t(tts: .down, voz: fuera).tono == .warn)
    }

    @Test func losDemasEstadosSonLosDeSiempre() {
        for e in [AgentState.notRunning, .looking, .noVerificado, .versionMismatch(agent: 1), .live(TextosDeServicios.status(phase: .notPaired))] {
            #expect(Textos.conexion(e, retirado: false, voz: nil, casa: nil) == Textos.titular(e))
        }
    }

    @Test func elAccesoDeOpenClawVaAparte() throws {
        let e = try #require(EstadoSistema.leer(#"{"services":{"orchestrator":{"state":"DEGRADED","pairing":"pending","approve_command":"x","scopes":null}}}"#))
        #expect(e.services?.acceso?.pairing == "pending" && e.services?.acceso?.approve_command == "x")
        // Another shape loses the access, never the state.
        let raro = try #require(EstadoSistema.leer(EstadoSistemaLectura.completo))
        #expect(raro.services?.acceso == nil && raro.services?.orchestrator?.estado == .reconnecting)
        #expect(Textos.permisosOpenClaw(["operator.read", "operator.write", "operator.admin"]) == "Permisos: leer, escribir y administrar")
    }

    static let viva = """
    {"services":{"orchestrator":{"state":"RECONNECTING","last_error":"ConnectError"},"stt":{"provider":"off","state":"DEGRADED"},"tts":{"provider":"piper","state":"CONNECTED"}},
     "totals":{"sessions_active":3,"sessions_opened":41,"sessions_closed":{"idle_timeout":13,"client_disconnect":21},"handshake_rejected":{},
               "turns":{"normal":1,"push":0},"turn_errors":{"codigo_nuevo":2}},
     "sessions":[{"session_id":"b","client_name":"Salón","age_s":60,"turn":{"kind":"idle","since_s":0}},
                 {"session_id":"c","client_name":"Rara","age_s":"mucho"},
                 {"session_id":"a","client_name":"Cocina","input_mode":"audio","output_mode":["audio","text"],"age_s":15120,"turn_count":3,
                  "turn":{"kind":"normal","since_s":12.4},"last_latencies":{"llm_first_token_ms":820.4,"tts_first_chunk_ms":null,"turn_e2e_ms":3210.0}}]}
    """

    @Test func quienEstaConectadoYQueHace() throws {
        let e = try #require(EstadoSistema.leer(Self.viva))
        // The oldest first, and an odd one lost alone.
        let s = try #require(e.sessions)
        #expect(s.map(\.nombre) == ["Cocina", "Salón"] && e.sesionesActivas == 3)
        #expect(s[0].trabaja && !s[1].trabaja)
        #expect(Textos.ahora(s[0]) == "Fogar contesta" && Textos.lleva(s[0]) == "12 s" && Textos.ahora(s[1]) == "En espera" && Textos.lleva(s[1]) == nil)
        #expect(Textos.modos(s[0]) == "voz → voz y texto" && Textos.modos(s[1]) == nil)
        #expect(Textos.medido(s[0].last_latencies?.turn_e2e_ms) == "3,2 s" && Textos.medido(nil) == "—")
        #expect(Textos.tramos(s[0].last_latencies).map(\.id) == ["Primera palabra", "Turno completo"] && Textos.tramos(nil).isEmpty)
        #expect(Textos.sesionHablada(s[0]) == "Cocina, voz a voz y texto, Fogar contesta desde hace 12 s, 3 turnos, el último, en 3,2 s, conectado desde hace 4 h 12 min")
        #expect([45, 720, 7200, 273_600].map(Textos.tiempo) == ["45 s", "12 min", "2 h", "3 d 4 h"])
    }

    @Test func losTotalesDicenSuMotivo() throws {
        let c = Textos.cifras(try #require(EstadoSistema.leer(Self.viva)).totals)
        #expect(c.map(\.id) == ["sesiones", "turno", "conexiones rechazadas", "turnos con error"] && c.map(\.valor) == [41, 1, 0, 2])
        #expect(c[0].detalle == "34 cerradas. Sobre todo: se fue el dispositivo" && c[1].detalle == nil && c[2].detalle == nil)
        #expect(c[3].detalle == "Sobre todo: OpenClaw rechazó la pregunta") // never the raw code
        #expect(Textos.cifras(nil).isEmpty)
    }

    /// Services only show when they fail; off on purpose is not failing.
    @Test func soloSeCuentaLoQueFalla() throws {
        let a = Textos.averias(try #require(EstadoSistema.leer(Self.viva)))
        #expect(a.map(\.titulo) == ["OpenClaw se está reconectando"] && a[0].error == "Último error: ConnectError")
        #expect(Textos.averias(nil).isEmpty)
        #expect(Textos.reintentos(6).hasSuffix("lleva 6 intentos.") && Textos.reintentos(0) == "El gateway lo reintenta solo.")
    }

    /// The panel's `turns.ts`: each stage from the end of the one before, the odd ones out.
    @Test func losTurnosSeCortanEnEtapas() throws {
        let d = try JSONDecoder().decode(DetalleSesion.self, from: Data(#"""
        {"events":[{"stage":"llm_first_token","ts_ms":1900,"turn":2},{"stage":"llm_start","ts_ms":1000,"turn":2},{"stage":"transcription_partial","ts_ms":900,"turn":2},
                   {"stage":"tts_done","ts_ms":500,"turn":1},{"stage":"sin hora","turn":2},{"stage":"session_end","ts_ms":9000,"turn":3}],
         "summary":{"duration_s":740,"avg_turn_e2e_ms":3810}}
        """#.utf8))
        #expect(d.turnos.map(\.id) == [1, 2])
        #expect(d.turnos[1].etapas == [.init(stage: "llm_start", desde: 0, hasta: 0), .init(stage: "llm_first_token", desde: 0, hasta: 900)])
        #expect(Textos.mediaSesion(d.summary) == "Media de la sesión: 3,8 s por turno, duró 12 min." && Textos.mediaSesion(nil) == nil)
        #expect(Textos.etapa("codigo_nuevo") == "Otro paso")
        #expect(Textos.empezo("2026-11-14T18:42:00.123456+00:00") != "—" && Textos.empezo("raro") == "—")
        #expect(Textos.resumenSesiones(abiertas: 1, conError: 2, total: 31) == "1 abierta ahora; 2 con error en las 31 últimas.")
    }

    /// What is heard is noted with the number of the turn before; what Fogar says unasked, with the last one's.
    @Test func loOidoVaConSuTurno() throws {
        func d(_ cuantos: Int) throws -> [TurnoSesion] {
            try JSONDecoder().decode(DetalleSesion.self, from: Data(#"""
            {"turn_count":\#(cuantos),"events":[
             {"stage":"transcription_final","ts_ms":1000,"turn":0},{"stage":"transcription_final","ts_ms":2000,"turn":0},{"stage":"llm_start","ts_ms":2040,"turn":1},
             {"stage":"tts_done","ts_ms":5000,"turn":1,"meta":{}},{"stage":"tts_start","ts_ms":90000,"turn":1,"meta":{"origin":"push"}},{"stage":"push_tts","ts_ms":95000,"turn":1},
             {"stage":"transcription_final","ts_ms":300000,"turn":1},{"stage":"session_revoked","ts_ms":900000,"turn":1}]}
            """#.utf8)).turnos
        }
        let uno = try d(1)
        #expect(uno.map(\.id) == [1] && uno[0].etapas.map(\.stage) == ["transcription_final", "llm_start", "tts_done"] && uno[0].total == 3000)
        // A turn that failed at once has only what was heard.
        #expect(try d(2).map { $0.etapas.count } == [3, 1])
    }

    @Test func soloEsBorradoElQueYaNoEstaYNadaTieneAbierto() throws {
        func s(_ e: String) throws -> SesionGuardada { try JSONDecoder().decode(SesionGuardada.self, from: Data(#"{"session_id":"s","client_id":"d","status":"\#(e)"}"#.utf8)) }
        let viva = try JSONDecoder().decode(EstadoSistema.Sesion.self, from: Data(#"{"session_id":"s","client_id":"d","client_name":"Reloj"}"#.utf8))
        #expect(try Textos.nombreSesion(s("completed"), aparatos: [:], borrados: ["d"], vivas: []) == "Dispositivo borrado")
        #expect(try Textos.nombreSesion(s("completed"), aparatos: [:], borrados: [], vivas: nil) == "Dispositivo sin identificar")
        #expect(try Textos.nombreSesion(s("active"), aparatos: [:], borrados: ["d"], vivas: nil) == "Dispositivo sin identificar")
        #expect(try Textos.nombreSesion(s("active"), aparatos: [:], borrados: ["d"], vivas: [viva]) == "Reloj")
    }

    @Test func fogarQueNoArrancaSoloSeMarca() {
        #expect([EstadoServicio.pendienteAprobacion, .desactivado, .noEncontrado].allSatisfy { Textos.noArrancaSolo($0) != nil })
        #expect([EstadoServicio.activo, .noIncluido, nil].allSatisfy { Textos.noArrancaSolo($0) == nil })
    }
}

@Suite struct ZonaDelHogar {
    @Test func seBuscaEnEspanolYSinTildes() {
        #expect(ZonaHoraria.buscar("madrid", con: "Europe/Madrid") == ["Europe/Madrid"])
        #expect(ZonaHoraria.buscar("buenos", con: "Europe/Madrid").contains { $0.hasSuffix("Buenos_Aires") })
        #expect(ZonaHoraria.buscar("america", con: "Europe/Madrid").contains("America/Lima"))
        #expect(ZonaHoraria.buscar("zzzz", con: "Europe/Madrid").isEmpty)
        // Saved in the gateway but unknown to this Mac: still there.
        #expect(ZonaHoraria.buscar("", con: "Europe/Inventada").contains("Europe/Inventada"))
        #expect(ZonaHoraria.nombre("America/Argentina/Buenos_Aires") == "Buenos Aires, Argentina")
    }
}

@Suite struct TrazoTests {
    @Test func leeElTrazoDelPrototipo() {
        let p = Trazo.leer("M34 140V100Q34 92 42 92H64C70 92 72 96 72 100Z")
        #expect(p.boundingRect.integral == CGRect(x: 34, y: 92, width: 38, height: 48))
        #expect(p.currentPoint == CGPoint(x: 34, y: 140))
    }
}
