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

    // MARK: The home's vocabulary

    private var terminos: [[String: any Sendable]] = [["id": 1, "term": "Joaquín", "source": "manual"], ["id": 2, "term": "Zigbee", "source": "learned"]]
    private var correcciones: [[String: any Sendable]] = [["id": 3, "from": "la vadora", "to": "lavadora", "source": "learned"]]
    private var siguiente = 4

    mutating func responder(_ op: WireGatewayOp, id: String?, sub: String?, cuerpo: [String: Any]) -> RespuestaSimulada? {
        func texto(_ k: String) -> String { cuerpo[k] as? String ?? "" }
        switch op {
        case .homeTerms: return RespuestaSimulada(200, terminos)
        case .homeRules: return RespuestaSimulada(200, correcciones)
        case .homeTermAdd:
            if let ya = terminos.first(where: { $0["term"] as? String == texto("term") }) { return RespuestaSimulada(200, ya) }
            terminos.append(["id": siguiente, "term": texto("term"), "source": "manual"])
            siguiente += 1
            return RespuestaSimulada(201, terminos.last)
        case .homeRuleAdd:
            if let ya = correcciones.first(where: { $0["from"] as? String == texto("from") }) {
                return ya["to"] as? String == texto("to") ? RespuestaSimulada(200, ya) : .error(409, "rule_exists")
            }
            correcciones.append(["id": siguiente, "from": texto("from"), "to": texto("to"), "source": "manual"])
            siguiente += 1
            return RespuestaSimulada(201, correcciones.last)
        case .homeTermDelete, .homeRuleDelete:
            func borra(_ l: inout [[String: any Sendable]]) -> Bool {
                guard let i = l.firstIndex(where: { "\($0["id"] as? Int ?? 0)" == sub }) else { return false }
                l.remove(at: i)
                return true
            }
            return (op == .homeTermDelete ? borra(&terminos) : borra(&correcciones)) ? RespuestaSimulada(204) : .error(404, "not_found")
        case .sessions: return RespuestaSimulada(200, Self.sesiones)
        case .session: return Self.sesion(id ?? "")
        default: return responder(op, id: id, cuerpo: cuerpo)
        }
    }

    // MARK: Sessions

    /// The open ones are those of the live state (`s-<device>`); then two days of the rest.
    private static var sesiones: [String: Any] {
        let vivas: [(String, Int, Double)] = [("d-1", 34, 11_520), ("d-2", 12, 9_800), ("d-4", 7, 4_300), ("d-6", 1, 610), ("d-90", 0, 45)]
        let abiertas = vivas.map { una("s-\($0.0)", $0.0, "active", $0.1, $0.2) }
        let resto = (1...26).map { (n: Int) -> [String: Any] in
            let estado = n == 5 ? "error" : n % 11 == 0 ? "revoked" : "completed"
            return una("s-\(n)", ["d-1", "d-2", "d-5", "d-77"][n % 4], estado, n % 7, 13_000 + 6_100 * Double(n))
        }
        return ["active": abiertas.count, "total": 31, "sessions": abiertas + resto]
    }

    private static func una(_ id: String, _ aparato: String, _ estado: String, _ turnos: Int, _ hace: Double) -> [String: Any] {
        let texto = aparato == "d-4"
        let fin: Any = estado == "active" ? NSNull() : fecha(300 - hace)
        let total: Any = turnos == 0 ? NSNull() : 2100 + 370 * turnos
        let tiempos: [String: Any] = ["llm_first_token_ms": 820, "tts_first_chunk_ms": 240, "turn_e2e_ms": total]
        return ["session_id": id, "client_id": aparato, "status": estado, "input_mode": texto ? "text" : "audio",
                "output_mode": texto ? ["text"] : ["audio", "text"], "started_at": fecha(-hace), "ended_at": fin, "turn_count": turnos, "last_latencies": tiempos]
    }

    private static func sesion(_ id: String) -> RespuestaSimulada {
        guard let s = (sesiones["sessions"] as? [[String: Any]])?.first(where: { $0["session_id"] as? String == id }) else { return .error(404, "not_found") }
        let n = s["turn_count"] as? Int ?? 0
        let etapas: [(String, Double)] = [("transcription_final", 0), ("llm_start", 40), ("llm_first_token", 860), ("tts_start", 1010), ("tts_first_chunk", 1250),
                                          ("llm_done", 2300), ("tts_done", 3200)]
        var sucesos: [[String: Any]] = []
        for t in 0..<n {
            let ritmo = 1 + Double(t % 5) / 5
            for (e, ms) in etapas { sucesos.append(["stage": e, "ts_ms": Double(t) * 60_000 + ms * ritmo, "elapsed_ms": 0, "turn": e == "transcription_final" ? t : t + 1, "meta": [String: Any]()]) }
        }
        var resumen: [String: Any] = ["turn_count": n, "duration_s": 740]
        if n > 0 { (resumen["avg_llm_first_token_ms"], resumen["avg_turn_e2e_ms"]) = (990, 3810) }
        return RespuestaSimulada(200, s.merging(["events": sucesos, "summary": resumen]) { $1 })
    }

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
