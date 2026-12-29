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
        struct Meta: Decodable, Equatable, Sendable { let origin: String? }
        let stage: String
        let ts_ms: Double
        let turn: Int
        let meta: Meta?
        /// What was heard is noted before its turn opens, with the number of the one before.
        var oido: Bool { stage == "transcription_final" || stage == "transcription_incomplete" }
        /// Not of any turn: the partials, how the session ended, and what Fogar said unasked (it
        /// carries the number of the last turn, maybe from long before).
        var suelto: Bool {
            ["transcription_partial", "session_end", "session_revoked", "agent_revoked", "scope_revoked", "push_tts"].contains(stage) || meta?.origin == "push"
        }
    }

    struct Resumen: Decodable, Equatable, Sendable {
        let duration_s: Double?
        let avg_llm_first_token_ms: Double?
        let avg_turn_e2e_ms: Double?
    }

    let turnos: [TurnoSesion]
    let summary: Resumen?

    private enum CodingKeys: CodingKey { case events, summary, turn_count }

    init(from d: any Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        turnos = TurnoSesion.agrupar(try c.decode([Suelto<Suceso>].self, forKey: .events).compactMap(\.valor), cuantos: try? c.decodeIfPresent(Int.self, forKey: .turn_count))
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

    /// `cuantos`: the turns opened so far; what was heard and never sent opens none.
    static func agrupar(_ sucesos: [DetalleSesion.Suceso], cuantos: Int?) -> [TurnoSesion] {
        let suyos = sucesos.filter { !$0.suelto }
        let ultimo = cuantos ?? suyos.filter { !$0.oido }.map(\.turn).max() ?? 0
        return Dictionary(grouping: suyos) { $0.oido ? $0.turn + 1 : $0.turn }
            .filter { $0.key > 0 && $0.key <= ultimo }
            .sorted { $0.key < $1.key }
            .map { n, l in
                // The turn counts from the last thing heard, as the gateway's own times do.
                let oido = l.lastIndex(where: \.oido)
                let orden = l.enumerated().filter { !$0.element.oido || $0.offset == oido }.sorted { ($0.element.ts_ms, $0.offset) < ($1.element.ts_ms, $1.offset) }.map(\.element)
                let t0 = orden[0].ts_ms
                var previo = 0.0
                return TurnoSesion(id: n, etapas: orden.map { s in
                    defer { previo = s.ts_ms - t0 }
                    return Etapa(stage: s.stage, desde: previo, hasta: s.ts_ms - t0)
                })
            }
    }
}

/// One session's turns: read again while it is open, once more when it closes, and until that last
/// read gets through.
@Observable
final class LecturaSesion {
    private(set) var detalle: DetalleSesion?
    private(set) var fallo: String?
    @ObservationIgnored private let pasarela: Pasarela
    @ObservationIgnored private let id: String
    /// Read once closed: nothing more to come.
    @ObservationIgnored private var acabada = false

    init(_ p: Pasarela, id: String) { (pasarela, self.id) = (p, id) }

    /// The view stops it by going away.
    func seguir(viva: Bool, cada: Duration = .seconds(5)) async {
        var fallos = 0
        while !acabada, !Task.isCancelled {
            do throws(FalloPasarela) {
                let d = try await pasarela.leer(DetalleSesion.self, .session, id: id)
                if d != detalle { detalle = d }
                if fallo != nil { fallo = nil }
                fallos = 0
                acabada = !viva
            } catch {
                guard !Task.isCancelled else { return }
                if case .rechazado(404, _) = error {
                    fallo = "Esa sesión ya no está en la memoria del gateway."
                    acabada = true
                } else {
                    let t = "No se han podido leer sus turnos. \(error.texto)"
                    if fallo != t { fallo = t }
                    fallos += 1
                }
            }
            if !acabada { try? await Task.sleep(for: cada * min(1 << min(fallos, 4), 12)) }
        }
    }
}

/// The home's devices, for the names and the kinds of the sessions'. One per account.
@Observable
final class NombresAparatos {
    /// By id; `nil`, not read (or not allowed).
    private(set) var aparatos: [String: AparatoHogar]?
    /// Looked for after they were seen, and not there.
    private(set) var borrados: Set<String> = []
    @ObservationIgnored private let pasarela: Pasarela
    /// Each id asks for one read, whatever comes of it.
    @ObservationIgnored private var pedidos: Set<String> = []
    @ObservationIgnored private var pendientes: Set<String> = []
    @ObservationIgnored private var leyendo = false

    init(_ p: Pasarela) { pasarela = p }

    /// Reads when one of `ids` is not known yet; those seen meanwhile wait for the next read.
    func buscar(_ ids: some Sequence<String>) async {
        pendientes.formUnion(ids)
        guard !leyendo else { return }
        leyendo = true
        defer { leyendo = false }
        while true {
            let tanda = pendientes.subtracting(pedidos).filter { aparatos?[$0] == nil }
            pendientes = []
            guard !tanda.isEmpty else { return }
            pedidos.formUnion(tanda)
            guard let l = try? await pasarela.leer([Suelto<AparatoHogar>].self, .devices) else { continue }
            let leidos = l.compactMap(\.valor)
            aparatos = Dictionary(leidos.map { ($0.id, $0) }) { a, _ in a }
            // One that could not be read may be the one missing.
            if leidos.count == l.count { borrados.formUnion(tanda.filter { aparatos?[$0] == nil }) }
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
        default: "Otro paso"
        }
    }

    /// Gone only when it was looked for and nothing of it is open; not known is told as such.
    static func nombreSesion(_ s: SesionGuardada, aparatos: [String: AparatoHogar]?, borrados: Set<String>, vivas: [EstadoSistema.Sesion]?) -> String {
        let nada = "Dispositivo sin identificar"
        guard let id = s.client_id else { return nada }
        return aparatos?[id]?.name ?? vivas?.first { $0.client_id == id }?.nombre ?? (borrados.contains(id) && s.status != "active" ? "Dispositivo borrado" : nada)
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
        fechaGateway(iso?.replacing(/\.\d+/, with: ""))?.formatted(estiloEmpezo) ?? "—"
    }

    /// Follows the Mac's calendar and zone (`.dateTime` does).
    private static let estiloEmpezo = Date.FormatStyle.dateTime.day().month(.abbreviated).hour().minute().locale(Locale(identifier: "es_ES"))
}
