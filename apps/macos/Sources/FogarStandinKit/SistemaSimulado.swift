import FogarWire
import Foundation

/// The home's system: its name and hour, the voice, OpenClaw and the plugin, all made up. The odd
/// cases come from what is asked, not from more commands:
/// - voice: an address with «caida» does not answer, the key «mala» is refused, and saving the
///   voice «docker» leaves a gateway that cannot be saved from outside (`etag` null);
/// - plugin: 1.5.0 asks for a consent and 1.3.2 fails; the rest install after a few reads.
struct SistemaSimulado: AreaSimulada {
    private var hogar: [String: any Sendable] = ["id": "h1", "name": "Casa de Sito", "agent": "main", "notify_client_id": NSNull(), "timezone": NSNull()]
    private var stt: [String: any Sendable] = ["provider": "fogar", "url": "127.0.0.1:8003", "token_set": true, "partials": false]
    private var tts: [String: any Sendable] = ["provider": "fogar", "url": "127.0.0.1:8005", "token_set": true]
    private var reserva = "off", pausa = 800, eleven = false, voz = "voz-de-ejemplo"
    private var version = 1, porReiniciar = false
    /// Reads left with the gateway down after a restart.
    private var caido = 0
    private var cerrado = false
    /// OpenClaw as `openclaw <state>` left it, and the retries while it is down.
    var openclaw = WireService.up { didSet { if openclaw != oldValue { intentos = 0 } } }
    private var intentos = 0
    private var plugin = "1.4.0", trabajo: [String: any Sendable]?, lecturas = 0
    private var comprobado = Date(timeIntervalSinceNow: -7200)

    mutating func responder(_ op: WireGatewayOp, id: String?, cuerpo: [String: Any]) -> RespuestaSimulada? {
        if caido > 0 {
            caido -= 1
            if caido == 0 { porReiniciar = false }
            return .error(503, "restarting")
        }
        switch op {
        case .home: return RespuestaSimulada(200, hogar)
        case .homeUpdate:
            if let z = cuerpo["timezone"] {
                guard let z = z as? String, TimeZone(identifier: z) != nil else { return .error(422, "invalid_timezone") }
                hogar["timezone"] = z
            }
            if let n = cuerpo["name"] as? String { hogar["name"] = n }
            return RespuestaSimulada(200, hogar)
        case .voice: return RespuestaSimulada(200, config)
        case .voiceVerify:
            let r = comprobar(cuerpo)
            return RespuestaSimulada(200, ["ok": r.allSatisfy { $0["ok"] as? Bool == true }, "results": r])
        case .voiceUpdate: return guardar(id, cuerpo)
        case .systemRestart:
            caido = 3
            return RespuestaSimulada(202, ["ok": true])
        case .speech:
            return RespuestaSimulada(200, ["stt": ["provider": stt["provider"], "state": "CONNECTED"],
                                           "tts": ["provider": tts["provider"], "state": "CONNECTED"], "audio_gate": "off"])
        case .orchestrator:
            let bien = openclaw == .up
            if !bien { intentos += 1 }
            return RespuestaSimulada(200, ["name": "openclaw", "state": bien ? "CONNECTED" : openclaw == .reconnecting ? "RECONNECTING" : "DEGRADED",
                                           "connected_at": bien ? Self.fecha(-10_800) as any Sendable : NSNull(), "reconnect_attempts": intentos,
                                           "last_error": bien ? NSNull() as any Sendable : "ConnectError: sin respuesta en 5 s"])
        case .orchestratorReconnect: return RespuestaSimulada(202, ["accepted": openclaw != .up])
        case .orchestratorAgents:
            return RespuestaSimulada(200, ["agents": [["agent": "main", "terminal": "server", "files": "server"],
                                                      ["agent": "ana", "terminal": "sandbox", "files": "sandbox"],
                                                      ["agent": "taller", "terminal": "none", "files": "server"]]])
        case .isolation: return RespuestaSimulada(200, aislamiento)
        case .isolationSet:
            guard cuerpo["confirm"] as? Bool == true else { return .error(400, "confirmation_required") }
            cerrado = true
            return RespuestaSimulada(200, aislamiento)
        case .plugin:
            avanzar()
            return RespuestaSimulada(200, estadoPlugin)
        case .pluginCheck:
            comprobado = Date()
            return RespuestaSimulada(200, estadoPlugin)
        case .pluginInstall:
            guard cuerpo["confirm"] as? Bool == true else { return .error(400, "confirmation_required") }
            guard let v = cuerpo["version"] as? String, ["1.5.0", "1.4.0", "1.3.2"].contains(v) else { return .error(422, "unknown_version") }
            guard trabajo?["status"] as? String != "installing" else { return .error(409, "install_in_progress") }
            lecturas = 0
            trabajo = ["version": v, "status": "installing", "started_at": Self.fecha(0), "acepta": cuerpo["accept_capabilities"] as? Bool == true]
            return RespuestaSimulada(202, ["job": trabajo ?? [:]])
        default: return nil
        }
    }

    private static func fecha(_ s: TimeInterval) -> String { ISO8601DateFormatter().string(from: Date(timeIntervalSinceNow: s)) }

    // MARK: Voice

    private var config: [String: Any] {
        ["stt": stt, "tts": tts, "stt_fallback": reserva, "stt_endpointing_ms": pausa,
         "elevenlabs": ["api_key_set": eleven, "tts_voice": voz] as [String: Any],
         "pending_restart": porReiniciar, "etag": voz == "docker" ? NSNull() : "e\(version)"]
    }

    private func comprobar(_ c: [String: Any]) -> [[String: Any]] {
        ["stt", "tts"].compactMap { parte in
            guard let s = c[parte] as? [String: Any], s["provider"] as? String != "off" else { return nil }
            let url = s["url"] as? String ?? (parte == "stt" ? stt : tts)["url"] as? String ?? ""
            let motivo = url.contains("caida") ? "unreachable" : s["token"] as? String == "mala" ? "rejected" : "ok"
            return ["part": parte, "ok": motivo == "ok", "reason": motivo, "detail": "Texto del gateway."]
        }
    }

    private mutating func guardar(_ id: String?, _ c: [String: Any]) -> RespuestaSimulada {
        guard let id else { return .error(428, "precondition_required") }
        guard voz != "docker" else { return .error(409, "config_file_missing") }
        guard id == "e\(version)" else { return .error(409, "config_changed") }
        let r = comprobar(c)
        guard r.allSatisfy({ $0["ok"] as? Bool == true }) else { return RespuestaSimulada(422, ["ok": false, "results": r]) }
        func poner(_ s: [String: any Sendable], _ n: [String: Any]?) -> [String: any Sendable] {
            guard let n else { return s }
            var s = s
            if let p = n["provider"] as? String { s["provider"] = p }
            if let u = n["url"] as? String { s["url"] = u }
            if let t = n["token"] as? String { s["token_set"] = !t.isEmpty }
            return s
        }
        stt = poner(stt, c["stt"] as? [String: Any])
        tts = poner(tts, c["tts"] as? [String: Any])
        if let p = c["transcriber_partials"] as? Bool { stt["partials"] = p }
        if let f = c["stt_fallback"] as? String { reserva = f }
        if let ms = c["stt_endpointing_ms"] as? Int { pausa = ms }
        if let e = c["elevenlabs"] as? [String: Any] {
            if e["api_key"] != nil { eleven = true }
            if let v = e["tts_voice"] as? String { voz = v }
        }
        version += 1
        porReiniciar = true
        return RespuestaSimulada(200, config.merging(["changed": Array(c.keys)]) { a, _ in a })
    }

    // MARK: OpenClaw

    private var aislamiento: [String: Any] {
        func a(_ k: String, _ antes: Any, _ propuesto: Any) -> [String: Any] { ["key": k, "current": cerrado ? propuesto : antes, "proposed": propuesto] }
        return ["settings": [a("tools.sessions.visibility", "all", "self"), a("tools.agentToAgent.enabled", false, false),
                             a("tools.elevated.enabled", NSNull(), false)], "applied": true]
    }

    private mutating func avanzar() {
        guard var t = trabajo, t["status"] as? String == "installing", let v = t["version"] as? String else { return }
        lecturas += 1
        guard lecturas >= 3 else { return }
        t["finished_at"] = Self.fecha(0)
        t["status"] = "failed"
        if v == "1.3.2" { t["reason"] = "install_failed" } else if v == "1.5.0", t["acepta"] as? Bool != true {
            t["reason"] = "consent_required"
            t["consent"] = ["tools": ["fogar_calendar", "fogar_lights"], "other": ["contracts.hooks"]] as [String: [String]]
        } else {
            t["status"] = "done"
            plugin = v
        }
        trabajo = t
    }

    private var estadoPlugin: [String: Any] {
        ["installed": plugin, "latest": "1.5.0", "can_install": true, "checked_at": ISO8601DateFormatter().string(from: comprobado),
         "job": trabajo ?? NSNull(),
         "available": [["version": "1.5.0", "published_at": "2026-12-20T09:00:00Z",
                        "notes": "## Novedades\n- El calendario se consulta desde la conversación.\n- Las luces se agrupan por habitación. <b>Esto no es negrita</b>"],
                       ["version": "1.4.0", "published_at": "2026-12-02T09:00:00Z", "notes": "- Corrige un corte al anunciar por los altavoces."],
                       ["version": "1.3.2", "published_at": "2026-11-09T09:00:00Z", "notes": ""]]]
    }
}
