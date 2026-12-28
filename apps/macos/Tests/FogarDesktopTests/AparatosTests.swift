import Foundation
import Testing
@testable import FogarDesktop

private func aparato(_ mas: String = "") throws -> AparatoHogar {
    let campos = #"{"id":"d","name":"Altavoz","key_fp":"aabbccdd","is_active":true,"client_type":"esp32","scopes":["conversations:write"],"stt_language":"es","stt_vad_thold":0.5,"tts_voice":"clara","tts_speed":1.0,"output_mode":["audio","text"],"silence_timeout_s":30.0,"push_enabled":true,"tool_calls_enabled":false"#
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
        b.elige(tipo: "web")
        #expect(!b.scopes.contains(BorradorAparato.ofreceHerramientas))
        b.elige(tipo: "screen")
        #expect(b.tipo == "screen" && b.scopes.contains(BorradorAparato.ofreceHerramientas))
    }

    @Test func deDondeSaleUnDispositivo() throws {
        let zona = TimeZone(secondsFromGMT: 0)!
        let a = try aparato(#","created_at":"2026-09-03T10:00:00.123456","tools":{"family":"tv","online":true,"tools":[]}"#)
        #expect(a.tools?.online == true && a.tools?.family == "tv")
        #expect(Textos.origen(a, zona: zona) == "Creado el 3 de septiembre de 2026 · huella aabb ccdd")
        #expect(Textos.origen(a, fresca: false, zona: zona).hasSuffix("huella sin comprobar"))
        #expect(Textos.origen(try aparato(), zona: zona) == "Huella aabb ccdd")
    }

    @Test func loQueDaUnCodigo() {
        var p = PermisosCodigo()
        #expect(json(p.plantilla) == #"{"scopes":["conversations:write"]}"#)
        p.puente = true
        p.herramientas = true
        #expect(json(p.plantilla) == #"{"client_type":"ha","scopes":["conversations:write","home:read","homeassistant:bridge","home:announce"]}"#)
        #expect(!PermisosCodigo.puedeControlar(["house.control"]) && PermisosCodigo.puedeControlar(["house.view", "house.control"]))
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
