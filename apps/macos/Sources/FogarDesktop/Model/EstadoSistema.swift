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

    nonisolated struct Totales: Decodable, Equatable, Sendable {
        let sessions_active: Int?
    }

    nonisolated struct Sesion: Decodable, Equatable, Sendable {
        let client_name: String?
    }

    nonisolated struct HomeAssistant: Decodable, Equatable, Sendable {
        let connected: Bool?
        let ha_version: String?
        let since: String?
    }

    let gateway: Gateway?
    let services: Servicios?
    let totals: Totales?
    let sessions: [Sesion]?
    let home_assistant: HomeAssistant?

    /// `nil` for anything that is not a JSON object of this shape.
    static func leer(_ json: String) -> EstadoSistema? {
        try? JSONDecoder().decode(EstadoSistema.self, from: Data(json.utf8))
    }

    /// Active sessions: the gateway's count, or the list's length when the count is missing.
    var sesionesActivas: Int? { totals?.sessions_active ?? sessions?.count }

    /// The devices with a session open, by name (empty when the gateway did not send the list).
    var aparatos: [String] {
        (sessions ?? []).compactMap { $0.client_name.flatMap { $0.isEmpty ? nil : $0 } }
    }
}
