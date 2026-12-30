import Foundation
import Testing
@testable import FogarDesktop

private func aparato(_ mas: String = "", tipo: String = "esp32", scopes: String = #""conversations:write""#) throws -> AparatoHogar {
    let campos = ##"{"id":"d","name":"Altavoz","key_fp":"aabbccdd","is_active":true,"client_type":"\##(tipo)","scopes":[\##(scopes)],"stt_language":"es","stt_vad_thold":0.5,"tts_voice":"clara","tts_speed":1.0,"output_mode":["audio","text"],"silence_timeout_s":30.0,"push_enabled":true,"tool_calls_enabled":false"##
    return try JSONDecoder().decode(AparatoHogar.self, from: Data((campos + mas + "}").utf8))
}

private func json(_ c: [String: Any]) -> String {
    (try? JSONSerialization.data(withJSONObject: c, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) } ?? ""
}

@Suite struct AparatosTests {
    @Test func soloSeMandaLoCambiado() throws {
        let base = BorradorAparato(try aparato())
        var b = base
        #expect(b.cambios(desde: base).isEmpty && b.errores(desde: base).isEmpty)
        #expect(base.umbral == "0,5" && base.velocidad == "1")
        b.velocidad = "1,25"
        b.tipo = ""
        b.permitidos = "Main, estudio"
        #expect(json(b.cambios(desde: base)) == #"{"allowed_agents":["main","estudio"],"client_type":null,"tts_speed":1.25}"#)
        b = base
        b.scopes.insert(BorradorAparato.controlaCasa)
        #expect(json(b.cambios(desde: base)) == #"{"scopes":["conversations:write","home:control"]}"#)
    }

    @Test func erroresSoloEnLoQueToco() throws {
        let base = BorradorAparato(try aparato(#","tts_voice":"""#))
        var b = base
        #expect(b.errores(desde: base).isEmpty)
        b.nombre = " "
        b.velocidad = "11"
        b.umbral = "mucho"
        b.agente = "otro"
        b.permitidos = "main"
        #expect(Set(b.errores(desde: base).keys) == [.nombre, .velocidad, .umbral, .agente])
    }

    @Test func loDeOtroNoSePisa() throws {
        let vieja = BorradorAparato(try aparato())
        var mia = vieja
        mia.scopes.insert("tools:provide")
        var nueva = vieja
        nueva.nombre = "Cocina"
        nueva.scopes = ["conversations:write", "home:control"]
        let r = mia.sobre(nueva, desde: vieja)
        #expect(r.nombre == "Cocina" && r.scopes == ["conversations:write", "home:control", "tools:provide"])
    }

    @Test func unaPantallaOfreceSusHerramientas() throws {
        var b = BorradorAparato(try aparato())
        b.elige(tipo: "web", delHogar: true)
        #expect(!b.scopes.contains(BorradorAparato.ofreceHerramientas))
        b.elige(tipo: "screen", delHogar: true)
        #expect(b.tipo == "screen" && b.scopes.contains(BorradorAparato.ofreceHerramientas))
        // Changed one's mind: nothing stays on. What was already on, does.
        b.elige(tipo: "esp32", delHogar: true)
        #expect(b == BorradorAparato(try aparato()))
        b.scopes.insert(BorradorAparato.ofreceHerramientas)
        b.elige(tipo: "screen", delHogar: true)
        b.elige(tipo: "web", delHogar: true)
        #expect(b.scopes.contains(BorradorAparato.ofreceHerramientas))
        // The gateway's news in between do not forget who switched it on; once saved, it is the device's.
        var c = BorradorAparato(try aparato())
        let base = c
        c.elige(tipo: "screen", delHogar: true)
        var movida = c.sobre(base, desde: base)
        movida.elige(tipo: "web", delHogar: true)
        #expect(!movida.scopes.contains(BorradorAparato.ofreceHerramientas))
        var guardada = c.sobre(BorradorAparato(try aparato(tipo: "screen", scopes: #""conversations:write","tools:provide""#)), desde: base)
        guardada.elige(tipo: "web", delHogar: true)
        #expect(guardada.scopes.contains(BorradorAparato.ofreceHerramientas))
        // The gateway refuses it in a person's.
        var suya = BorradorAparato(try aparato())
        suya.elige(tipo: "screen", delHogar: false)
        #expect(!suya.scopes.contains(BorradorAparato.ofreceHerramientas))
    }

    @Test func dejarDeSerHomeAssistantPierdeLaCasa() throws {
        let base = BorradorAparato(try aparato(tipo: "ha", scopes: #""conversations:write","homeassistant:bridge""#))
        try #require(base.tipo == "ha")
        var b = base
        #expect(!b.pierdeLaCasa(desde: base))
        b.elige(tipo: "web", delHogar: true)
        #expect(b.pierdeLaCasa(desde: base))
        b.elige(tipo: "ha", delHogar: true)
        #expect(!b.pierdeLaCasa(desde: base))
        var sinPuente = BorradorAparato(try aparato())
        sinPuente.elige(tipo: "web", delHogar: true)
        #expect(!sinPuente.pierdeLaCasa(desde: BorradorAparato(try aparato())))
    }

    @Test func deDondeSaleUnDispositivo() throws {
        let zona = TimeZone(secondsFromGMT: 0)!
        let a = try aparato(#","created_at":"2026-09-03T10:00:00.123456","tools":{"family":"tv","online":true,"tools":[]}"#)
        #expect(a.tools?.online == true && a.tools?.family == "tv")
        #expect(Textos.origen(a, zona: zona) == "Creado el 3 de septiembre de 2026 · huella aabb ccdd")
        #expect(Textos.origen(a, fresca: false, zona: zona).hasSuffix("huella sin comprobar"))
        #expect(Textos.origen(try aparato(), zona: zona) == "Huella aabb ccdd")
    }

    /// The gateway refuses the key of another person's device to everyone, an owner too.
    @Test func laClaveDelDeOtroNoSeOfrece() throws {
        let dueno = Alcance(yo: "yo", dueno: true, permisos: ["devices"], agentes: nil, roles: Roles())
        #expect(try dueno.cambiaClave(aparato()) && dueno.cambiaClave(aparato(#","user_id":"yo""#)))
        #expect(try !dueno.cambiaClave(aparato(#","user_id":"otra""#)))
    }

    @Test func loQueDaUnCodigo() {
        var p = PermisosCodigo()
        #expect(json(p.plantilla) == #"{"scopes":["conversations:write"]}"#)
        p.puente = true
        p.herramientas = true
        #expect(json(p.plantilla) == #"{"client_type":"ha","scopes":["conversations:write","home:read","homeassistant:bridge","home:announce"]}"#)
        func a(_ sesion: Set<String>, rol: [String]? = nil, dueno: Bool = false) -> Alcance {
            Alcance(yo: "yo", dueno: dueno, permisos: sesion, agentes: nil, roles: Roles(), deMiRol: rol)
        }
        #expect(!PermisosCodigo.puedeControlar(a(["house.control"])) && PermisosCodigo.puedeControlar(a(["house.view", "house.control"])))
        // A session from before `house.announce`: the role is what counts.
        let vieja: Set = ["house.view", "status", "house.open"]
        #expect(!PermisosCodigo.puedePuente(a(vieja)) && PermisosCodigo.puedePuente(a(vieja, dueno: true)))
        #expect(PermisosCodigo.puedePuente(a(vieja, rol: vieja + ["house.announce"])) && !PermisosCodigo.puedePuente(a(vieja, rol: ["house.view"])))
        #expect(PermisosCodigo.porque(a(vieja, dueno: true), PermisosCodigo.puedePuente) == nil)
        #expect(PermisosCodigo.porque(a(vieja), PermisosCodigo.puedePuente)?.contains("sesión") == true)
        #expect(PermisosCodigo.porque(a(vieja, rol: []), PermisosCodigo.puedePuente)?.contains("rol no") == true)
    }

    @Test func desdeCuando() throws {
        let zona = try #require(TimeZone(identifier: "Europe/Madrid"))
        let ahora = try #require(Textos.fechaGateway("2026-12-17T20:00:00Z"))
        func con(_ s: String) throws -> String {
            Textos.conectado(try aparato(#","connected":true,"connected_since":"\#(s)""#), ahora: ahora, zona: zona)
        }
        // Without its zone it is UTC; the fraction has microseconds.
        #expect(try con("2026-12-17T07:12:00.123456") == "Conectado desde las 8:12")
        #expect(try con("2026-12-17T00:05:00Z") == "Conectado desde la 1:05")
        #expect(try con("2026-12-16T23:30:00Z") == "Conectado desde las 0:30")
        #expect(try con("2026-12-16T12:00:00Z") == "Conectado desde ayer")
        #expect(Textos.conectado(try aparato(), ahora: ahora, zona: zona) == "Sin sesión")
        #expect(Textos.ultimaVez("2026-12-17T19:55:00Z", ahora: ahora, zona: zona) == "hace 5 min")
        #expect(Textos.ultimaVez(nil) == "nunca")
        #expect(Textos.reloj(595) == "9:55" && Textos.reloj(-3) == "0:00")
    }
}
