import FogarWire
import Foundation

/// The stand-in's timers, reminders and alerts (IPC v20), with the agent's rules and no clock of
/// its own: `fogar-standin` says when time passes. Synthetic data.
public struct AvisosSimulados: Sendable, Equatable {
    public private(set) var alertas: [WireAlert] = []
    public private(set) var automatizaciones: [WireAutomation] = []
    /// `false`: a gateway without them; both views are `null`.
    public var disponible = true
    /// No room for one more: snoozing is refused.
    public var lleno = false
    /// The next voices end so instead of playing (`nil`: they play).
    public var fallaVoz: WireListenState?
    /// The connection whose alert loads or plays.
    public private(set) var vozDe: Int?
    /// Their voice already played by itself: it does so once.
    private var oidas: Set<String> = []
    private var numero = 0

    public init() {}

    public init(ejemplosEn ahora: Date) {
        let ms = Self.ms(ahora)
        func pon(_ kind: WireAlertKind, _ texto: String?, en s: Int, dias: [WireWeekday] = [], casa: Bool = false) {
            numero += 1
            automatizaciones.append(WireAutomation(id: "auto-\(numero)", kind: kind, text: texto, next_ms: ms + s * 1000,
                                                   duration_s: kind == .timer ? UInt32(s) : nil, days: dias, home: casa))
        }
        pon(.timer, "Pasta", en: 30)
        pon(.timer, nil, en: 25 * 60)
        pon(.reminder, "Llamar al taller", en: 20 * 3600)
        pon(.reminder, "Sacar la basura", en: 26 * 3600, dias: [.mon, .wed, .fri], casa: true)
        pon(.reminder, "Regar las plantas", en: 9 * 86_400)
    }

    static func ms(_ d: Date) -> Int { Int(d.timeIntervalSince1970 * 1000) }

    public var vistaAlertas: WireAlerts { WireAlerts(alerts: disponible ? alertas : nil) }
    public var vistaAutomatizaciones: WireAutomations {
        WireAutomations(automations: disponible ? automatizaciones.sorted { $0.next_ms < $1.next_ms } : nil)
    }

    public var siguienteMs: Int? { automatizaciones.map(\.next_ms).min() }
    public func hay(_ id: String) -> Bool { alertas.contains { $0.id == id } }
    public var cargando: String? { alertas.first { $0.voice == .loading }?.id }
    public var sonando: String? { alertas.first { $0.voice == .playing }?.id }

    /// What is due leaves its alert; a repeated one goes on, the rest end.
    public mutating func vencer(ahora: Date) {
        for a in automatizaciones where a.next_ms <= Self.ms(ahora) {
            automatizaciones.removeAll { $0.id == a.id }
            nueva(a.kind, a.text, ms: a.next_ms, suena: true, casa: a.home, ahora: ahora)
            guard !a.days.isEmpty else { continue }
            // shortcut: the next day, whatever `days` says; enough to see the row go on.
            automatizaciones.append(WireAutomation(id: a.id, kind: a.kind, text: a.text, next_ms: a.next_ms + 86_400_000,
                                                   duration_s: a.duration_s, days: a.days, home: a.home))
        }
    }

    /// An alert right now, due `hace` seconds ago.
    public mutating func avisar(_ texto: String?, suena: Bool = true, hace: Int = 0, ahora: Date) {
        nueva(texto == nil ? .timer : .reminder, texto, ms: Self.ms(ahora) - hace * 1000, suena: suena, casa: false, ahora: ahora)
    }

    /// An order that just ended so, or waits; silent.
    public mutating func encargar(_ nombre: String?, _ resultado: WireOrderOutcome?, fijo: Bool, ahora: Date) {
        numero += 1
        alertas.insert(WireAlert(id: "aviso-\(numero)", kind: .order, text: nombre, due_ms: Self.ms(ahora), late: false, ring: false,
                                 ring_until_ms: nil, home: false, conversation: "conv-compra", voice: nil, outcome: resultado,
                                 sticky: fijo), at: 0)
    }

    /// `false`: it does not wait.
    public mutating func continuar(_ id: String) -> Bool {
        guard alertas.contains(where: { $0.id == id && $0.outcome == .waiting }) else { return false }
        visto(id)
        return true
    }

    private mutating func nueva(_ kind: WireAlertKind, _ texto: String?, ms: Int, suena: Bool, casa: Bool, ahora: Date) {
        numero += 1
        let tarde = Self.ms(ahora) - ms > 60_000
        // A timer rings for ten minutes; a reminder, until it is seen.
        alertas.insert(WireAlert(id: "aviso-\(numero)", kind: kind, text: texto, due_ms: ms, late: tarde, ring: suena,
                                 ring_until_ms: kind == .timer && !tarde ? ms + 600_000 : nil, home: casa,
                                 conversation: casa ? nil : "conv-compra", voice: nil, outcome: nil, sticky: false), at: 0)
    }

    public mutating func visto(_ id: String) {
        if hay(id), [cargando, sonando].contains(id) { callar() }
        alertas.removeAll { $0.id == id }
    }

    /// The same in ten minutes, and this one seen; `false` with no room, and this one stays.
    public mutating func posponer(_ id: String, ahora: Date) -> Bool {
        guard let a = alertas.first(where: { $0.id == id }) else { return true }
        guard !lleno else { return false }
        numero += 1
        automatizaciones.append(WireAutomation(id: "auto-\(numero)", kind: a.kind == .order ? .reminder : a.kind, text: a.text, next_ms: Self.ms(ahora) + 600_000,
                                               duration_s: a.kind == .timer ? 600 : nil, days: [], home: a.home))
        visto(id)
        return true
    }

    public mutating func cancelar(_ id: String) { automatizaciones.removeAll { $0.id == id } }

    // MARK: The voice

    mutating func enPantalla(_ id: String, callado: Bool, conexion: Int, ahora: Date) {
        guard let a = alertas.first(where: { $0.id == id }), a.ring, a.ring_until_ms.map({ $0 > Self.ms(ahora) }) ?? true,
              oidas.insert(id).inserted, !callado else { return }
        hablar(id, conexion: conexion)
    }

    mutating func hablar(_ id: String, conexion: Int) {
        vozDe = fallaVoz == nil ? conexion : nil
        voz(id, fallaVoz ?? .loading)
    }

    public mutating func sonar() { if let id = cargando { voz(id, .playing) } }

    /// The voice ended or was stopped.
    public mutating func callar() {
        for id in [cargando, sonando].compactMap(\.self) { voz(id, nil) }
        vozDe = nil
    }

    private mutating func voz(_ id: String, _ v: WireListenState?) {
        alertas = alertas.map {
            $0.id != id ? $0 : WireAlert(id: $0.id, kind: $0.kind, text: $0.text, due_ms: $0.due_ms, late: $0.late, ring: $0.ring,
                                         ring_until_ms: $0.ring_until_ms, home: $0.home, conversation: $0.conversation, voice: v,
                                         outcome: $0.outcome, sticky: $0.sticky)
        }
    }
}
