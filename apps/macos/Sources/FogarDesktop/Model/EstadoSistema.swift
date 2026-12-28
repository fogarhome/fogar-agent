import FogarWire
import Foundation

/// The gateway's `GET /system/state` (IPC v9, administrators), only what the app shows: the
/// dashboard's «Sistema». Tolerant: every field optional and unknown keys ignored, so a gateway
/// that adds or drops a block never blanks the screen. Kept in memory only, never logged.
nonisolated struct EstadoSistema: Decodable, Equatable, Sendable {
    nonisolated struct Gateway: Decodable, Equatable, Sendable {
        let version: String?
        let uptime_s: Double?
    }

    nonisolated struct Servicio: Decodable, Equatable, Sendable {
        /// `CONNECTED`, `RECONNECTING`, `DEGRADED` (the gateway's ConnectionState).
        let state: String?
        let last_error: String?
        let provider: String?

        /// Like the agent's `orchestrator_state`: DEGRADED is down, anything else unknown.
        var estado: WireService {
            switch state ?? "" {
            case "CONNECTED": .up
            case "RECONNECTING": .reconnecting
            case "DEGRADED": .down
            default: .unknown
            }
        }
    }

    /// How the gateway is let into OpenClaw. Never a secret; absent without the permission to see it.
    nonisolated struct Acceso: Decodable, Equatable, Sendable {
        /// `paired`, `not_required`, `pending`, `identity_required`, `unknown`.
        let pairing: String?
        let scopes: [String]?
        /// With `pending`: the command that approves it on OpenClaw's machine, in the gateway's words.
        let approve_command: String?
        let identity_error_text: String?
    }

    nonisolated struct Servicios: Decodable, Equatable, Sendable {
        let orchestrator: Servicio?
        let stt: Servicio?
        let tts: Servicio?
        let acceso: Acceso?

        private enum CodingKeys: CodingKey { case orchestrator, stt, tts }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            orchestrator = try c.decodeIfPresent(Servicio.self, forKey: .orchestrator)
            stt = try c.decodeIfPresent(Servicio.self, forKey: .stt)
            tts = try c.decodeIfPresent(Servicio.self, forKey: .tts)
            // Apart: an access of another shape must not blank the whole state.
            acceso = try? c.decodeIfPresent(Acceso.self, forKey: .orchestrator)
        }
    }

    /// What it has done since it was turned on. The maps go by the gateway's reason codes.
    nonisolated struct Totales: Decodable, Equatable, Sendable {
        nonisolated struct Turnos: Decodable, Equatable, Sendable { let normal: Int?; let push: Int? }
        let sessions_active: Int?
        let sessions_opened: Int?
        let sessions_closed: [String: Int]?
        let handshake_rejected: [String: Int]?
        let turns: Turnos?
        let turn_errors: [String: Int]?
    }

    /// A device with a session open.
    nonisolated struct Sesion: Decodable, Equatable, Identifiable, Sendable {
        nonisolated struct Turno: Decodable, Equatable, Sendable {
            /// `idle`, `normal` (it answers) or `push` (it speaks first).
            let kind: String?
            let since_s: Double?
        }

        nonisolated struct Tiempos: Decodable, Equatable, Sendable {
            let llm_first_token_ms: Double?
            let tts_first_chunk_ms: Double?
            let turn_e2e_ms: Double?
        }

        let session_id: String?
        let client_id: String?
        let client_name: String?
        let input_mode: String?
        let output_mode: [String]?
        let age_s: Double?
        let turn: Turno?
        let turn_count: Int?
        let last_latencies: Tiempos?

        var id: String { session_id ?? client_id ?? client_name ?? "" }
        var nombre: String { client_name.flatMap { $0.isEmpty ? nil : $0 } ?? "Sin nombre" }
        var trabaja: Bool { turn?.kind.map { $0 != "idle" } ?? false }
    }

    nonisolated struct HomeAssistant: Decodable, Equatable, Sendable {
        nonisolated struct Tunel: Decodable, Equatable, Sendable { let status: String? }
        let connected: Bool?
        let ha_version: String?
        let since: String?
        /// Only while connected: `ready`, `syncing`, `unavailable`… (the states of `house`).
        let tunnel: Suelto<Tunel>?
    }

    let gateway: Gateway?
    let services: Servicios?
    let totals: Totales?
    /// The oldest first, so nobody changes places while they stay.
    let sessions: [Sesion]?
    let home_assistant: HomeAssistant?

    private enum CodingKeys: CodingKey { case gateway, services, totals, sessions, home_assistant }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        gateway = try c.decodeIfPresent(Gateway.self, forKey: .gateway)
        services = try c.decodeIfPresent(Servicios.self, forKey: .services)
        home_assistant = try c.decodeIfPresent(HomeAssistant.self, forKey: .home_assistant)
        // Totals or a session of another shape are lost alone, never the whole state.
        totals = try? c.decodeIfPresent(Totales.self, forKey: .totals)
        sessions = (try? c.decodeIfPresent([Suelto<Sesion>].self, forKey: .sessions))?.compactMap(\.valor)
            .sorted { ($1.age_s ?? 0, $0.id) < ($0.age_s ?? 0, $1.id) }
    }

    /// `nil` for anything that is not a JSON object of this shape.
    static func leer(_ json: String) -> EstadoSistema? {
        try? JSONDecoder().decode(EstadoSistema.self, from: Data(json.utf8))
    }

    /// Active sessions: the gateway's count, or the list's length when the count is missing.
    var sesionesActivas: Int? { totals?.sessions_active ?? sessions?.count }
}
