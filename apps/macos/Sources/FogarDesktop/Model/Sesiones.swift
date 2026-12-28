import FogarWire
import Foundation
import Observation

/// A session the gateway remembers (`sessions`), open or not.
nonisolated struct SesionGuardada: Decodable, Equatable, Identifiable, Sendable {
    let session_id: String
    let client_id: String?
    /// `active`, `completed`, `error` or `revoked` (may grow).
    let status: String?
    let input_mode: String?
    let output_mode: [String]?
    let started_at: String?
    let turn_count: Int?
    let last_latencies: EstadoSistema.Sesion.Tiempos?
    var id: String { session_id }
}

/// Which sessions the list shows.
nonisolated enum FiltroSesiones: String, CaseIterable, Identifiable, Sendable {
    case todas, active, completed, error, revoked
    var id: Self { self }

    var nombre: String {
        switch self {
        case .todas: "Todas"
        case .active: "Abiertas"
        case .completed: "Cerradas"
        case .error: "Con error"
        case .revoked: "Retiradas"
        }
    }

    func deja(_ s: SesionGuardada) -> Bool { self == .todas || s.status == rawValue }
}

/// One session with everything that happened in it (`session`).
nonisolated struct DetalleSesion: Decodable, Equatable, Sendable {
    struct Suceso: Decodable, Equatable, Sendable {
        let stage: String
        let ts_ms: Double
        let turn: Int
    }

    struct Resumen: Decodable, Equatable, Sendable {
        let duration_s: Double?
        let avg_llm_first_token_ms: Double?
        let avg_turn_e2e_ms: Double?
    }

    let turnos: [TurnoSesion]
    let summary: Resumen?

    private enum CodingKeys: CodingKey { case events, summary }

    init(from d: any Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        turnos = TurnoSesion.agrupar(try c.decode([Suelto<Suceso>].self, forKey: .events).compactMap(\.valor))
        summary = try? c.decodeIfPresent(Resumen.self, forKey: .summary)
    }
}

/// A turn cut into its stages, each from the end of the one before (the panel's `lib/turns.ts`).
nonisolated struct TurnoSesion: Equatable, Identifiable, Sendable {
    struct Etapa: Equatable, Sendable {
        let stage: String
        /// From the turn's start, in ms.
        let desde, hasta: Double
        /// What the person waits for: the first word and the first sound.
        var clave: Bool { stage == "llm_first_token" || stage == "tts_first_chunk" }
    }

    let id: Int
    let etapas: [Etapa]
    var total: Double { etapas.last?.hasta ?? 0 }

    static func agrupar(_ sucesos: [DetalleSesion.Suceso]) -> [TurnoSesion] {
        // The partials say nothing here, and the end of the session belongs to no turn.
        Dictionary(grouping: sucesos.filter { $0.stage != "transcription_partial" && $0.stage != "session_end" }, by: \.turn)
            .sorted { $0.key < $1.key }
            .map { n, l in
                let orden = l.enumerated().sorted { ($0.element.ts_ms, $0.offset) < ($1.element.ts_ms, $1.offset) }.map(\.element)
                let t0 = orden[0].ts_ms
                var previo = 0.0
                return TurnoSesion(id: n, etapas: orden.map { s in
                    defer { previo = s.ts_ms - t0 }
                    return Etapa(stage: s.stage, desde: previo, hasta: s.ts_ms - t0)
                })
            }
    }
}

/// The list of sessions, read again while it is in sight.
@Observable
final class Sesiones {
    private(set) var lista: [SesionGuardada]?
    private(set) var fallo: String?
    @ObservationIgnored private let pasarela: Pasarela

    init(_ p: Pasarela) { pasarela = p }

    private nonisolated struct Respuesta: Decodable { let sessions: [Suelto<SesionGuardada>] }

    /// The newest first. A read that fails keeps what there was.
    func leer() async {
        do {
            let l = try await pasarela.leer(Respuesta.self, .sessions).sessions.compactMap(\.valor).sorted { ($0.started_at ?? "", $0.id) > ($1.started_at ?? "", $1.id) }
            if l != lista { lista = l }
            if fallo != nil { fallo = nil }
        } catch where fallo != error.texto { fallo = error.texto } catch {}
    }

    /// About as often as the panel; the view stops it by going away.
    func seguir() async {
        while !Task.isCancelled {
            await leer()
            try? await Task.sleep(for: .seconds(5))
        }
    }

    func cuantas(_ f: FiltroSesiones) -> Int { (lista ?? []).count(where: f.deja) }
}

extension Textos {
    static func etapa(_ s: String) -> String {
        switch s {
        case "transcription_final": "Fogar ha oído todo"
        case "transcription_incomplete": "Lo oído, a medias"
        case "llm_start": "Pregunta a OpenClaw"
        case "llm_first_token": "Primera palabra"
        case "llm_done": "Respuesta completa"
        case "tts_start": "Empieza la voz"
        case "tts_first_chunk": "Primer sonido"
        case "tts_done": "Voz terminada"
        case "client_slow": "Dispositivo lento"
        case "session_revoked": "Acceso retirado"
        case "agent_revoked": "Agente retirado"
        case "scope_revoked": "Permiso retirado"
        default: "Otro paso"
        }
    }

    /// Gone only when the devices are read, it is not among them and nothing of it is open.
    static func nombreSesion(_ s: SesionGuardada, aparatos: [String: AparatoHogar]?, vivas: [EstadoSistema.Sesion]?) -> String {
        guard let id = s.client_id else { return "Sin nombre" }
        return aparatos?[id]?.name ?? vivas?.first { $0.client_id == id }?.nombre
            ?? (aparatos == nil || s.status == "active" ? "Sin nombre" : "Dispositivo borrado")
    }

    static func estadoSesion(_ s: String?) -> String {
        switch s {
        case "active": "Abierta"
        case "completed": "Cerrada"
        case "error": "Con error"
        case "revoked": "Clave o agente retirado"
        default: "Sin estado"
        }
    }

    /// «Media de la sesión: 3,2 s por turno, 820 ms hasta la primera palabra, duró 12 min.»
    static func mediaSesion(_ r: DetalleSesion.Resumen?) -> String? {
        let partes = [r?.avg_turn_e2e_ms.map { "\(medido($0)) por turno" }, r?.avg_llm_first_token_ms.map { "\(medido($0)) hasta la primera palabra" },
                      r?.duration_s.map { "duró \(tiempo($0))" }].compactMap { $0 }
        return partes.isEmpty ? nil : "Media de la sesión: \(partes.joined(separator: ", "))."
    }

    static func resumenSesiones(abiertas: Int, conError: Int, total: Int) -> String {
        let a = abiertas == 0 ? "Ninguna abierta ahora" : "\(abiertas) \(abiertas == 1 ? "abierta" : "abiertas") ahora"
        return a + (conError > 0 ? "; \(conError) con error en las \(total) últimas." : ".")
    }

    /// «14 nov, 18:42».
    static func empezo(_ iso: String?) -> String {
        fechaGateway(iso?.replacing(/\.\d+/, with: ""))?.formatted(.dateTime.day().month(.abbreviated).hour().minute().locale(Locale(identifier: "es_ES"))) ?? "—"
    }
}
