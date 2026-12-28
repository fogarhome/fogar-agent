import FogarWire
import Foundation
import Testing
@testable import FogarStandinKit

@Suite struct SistemaSimuladoTests {
    private func dic(_ r: RespuestaSimulada?) throws -> [String: Any] {
        let r = try #require(r)
        return try #require(try JSONSerialization.jsonObject(with: Data(r.json.utf8)) as? [String: Any])
    }

    @Test func guardarLaVozPideElEtagDeLaUltimaLectura() throws {
        var s = SistemaSimulado()
        let primera = try dic(s.responder(.voice, id: nil, cuerpo: [:]))
        let e = try #require(primera["etag"] as? String)
        #expect(s.responder(.voiceUpdate, id: nil, cuerpo: [:])?.estado == 428)
        #expect(s.responder(.voiceUpdate, id: e, cuerpo: ["stt_endpointing_ms": 0])?.estado == 200)
        let otra = s.responder(.voiceUpdate, id: e, cuerpo: ["stt_endpointing_ms": 300]) // the etag is old now
        #expect(otra?.estado == 409 && otra?.json.contains("config_changed") == true)
        let v = try dic(s.responder(.voice, id: nil, cuerpo: [:]))
        #expect(v["stt_endpointing_ms"] as? Int == 0 && v["pending_restart"] as? Bool == true)
        // The restart: gone for a while, then back without anything pending.
        #expect(s.responder(.systemRestart, id: nil, cuerpo: [:])?.estado == 202)
        #expect(s.responder(.voice, id: nil, cuerpo: [:])?.estado == 503)
        _ = s.responder(.voice, id: nil, cuerpo: [:])
        _ = s.responder(.voice, id: nil, cuerpo: [:])
        #expect(try dic(s.responder(.voice, id: nil, cuerpo: [:]))["pending_restart"] as? Bool == false)
    }

    @Test func elVocabularioDelHogarCambiaYOpenClawCuentaIntentos() throws {
        var s = SistemaSimulado()
        #expect(s.responder(.homeRuleAdd, id: "h", sub: nil, cuerpo: ["from": "la vadora", "to": "otra"])?.estado == 409)
        #expect(s.responder(.homeTermAdd, id: "h", sub: nil, cuerpo: ["term": "Joaquín"])?.estado == 200)
        #expect(s.responder(.homeTermDelete, id: "h", sub: "1", cuerpo: [:])?.estado == 204)
        #expect(s.responder(.homeTermDelete, id: "h", sub: "1", cuerpo: [:])?.estado == 404)
        s.openclaw = .down
        _ = s.responder(.orchestrator, id: nil, sub: nil, cuerpo: [:])
        #expect(try dic(s.responder(.orchestrator, id: nil, sub: nil, cuerpo: [:]))["reconnect_attempts"] as? Int == 2)
        #expect(try dic(s.responder(.session, id: "s-d-90", sub: nil, cuerpo: [:]))["events"] as? [String] == [])
        #expect(s.responder(.session, id: "nada", sub: nil, cuerpo: [:])?.estado == 404)
    }

    @Test func loQueNoRespondeNoSeGuarda() throws {
        var s = SistemaSimulado()
        let r = s.responder(.voiceUpdate, id: "e1", cuerpo: ["tts": ["provider": "fogar", "url": "caida:1", "token": "x"]])
        #expect(r?.estado == 422)
        #expect(try dic(r)["ok"] as? Bool == false)
        #expect(try dic(s.responder(.voice, id: nil, cuerpo: [:]))["etag"] as? String == "e1")
    }

    @Test func elPluginPideSuPermisoYLuegoSeInstala() throws {
        var s = SistemaSimulado()
        #expect(s.responder(.pluginInstall, id: nil, cuerpo: ["version": "1.5.0"])?.estado == 400)
        func instalar(_ c: [String: Any]) throws -> [String: Any] {
            #expect(s.responder(.pluginInstall, id: nil, cuerpo: c)?.estado == 202)
            var p: [String: Any] = [:]
            for _ in 0..<3 { p = try dic(s.responder(.plugin, id: nil, cuerpo: [:])) }
            return p
        }
        var p = try instalar(["version": "1.5.0", "confirm": true])
        #expect((p["job"] as? [String: Any])?["reason"] as? String == "consent_required" && p["installed"] as? String == "1.4.0")
        p = try instalar(["version": "1.5.0", "confirm": true, "accept_capabilities": true])
        #expect((p["job"] as? [String: Any])?["status"] as? String == "done" && p["installed"] as? String == "1.5.0")
    }
}
