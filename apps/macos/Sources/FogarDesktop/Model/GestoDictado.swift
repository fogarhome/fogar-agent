import Foundation

/// The three ways to dictate, each with its own shortcut (Sito, 2026-12-22). Only the person ends
/// the first two, however long they pause; the core's 5 minute limit is the net for all.
nonisolated enum ModoDictado: String, CaseIterable, Codable, Sendable {
    /// Records while the shortcut is held; releasing it ends the take.
    case mantener
    /// One press starts, the next one ends.
    case manosLibres
    /// One press starts; the core ends it on silence (or the next press does).
    case hastaCallar
}

/// A modifier key alone as a shortcut: of `simple`, of `doble` (tapped twice) or of both, if `simple`
/// is the held one. Held to dictate, it acts at once. For the tap modes it acts on its release, and
/// only if no other key came in between: typing @ with right ⌥ + 2 neither starts a take nor ends
/// one. Tapped twice, it starts on the second press and one more tap ends it.
nonisolated struct TeclaSuelta: Equatable, Sendable {
    nonisolated struct Tecla: Equatable, Sendable {
        var codigo: UInt16
        var simple: ModoDictado?
        var doble: ModoDictado?
    }

    /// The longest press that is a tap, and the longest wait between the two, in seconds.
    static let toque = 0.2
    static let entreToques = 0.35

    private nonisolated enum Papel: Equatable, Sendable { case normal, empiezaDoble, terminaDoble }

    private var pulsada: Tecla?
    private var limpia = false
    private var papel = Papel.normal
    private var desde: TimeInterval = 0
    /// The last clean tap of a key that has a `doble`, and when it ended.
    private var ultimo: (codigo: UInt16, fin: TimeInterval)?

    static func == (a: Self, b: Self) -> Bool {
        a.pulsada == b.pulsada && a.limpia == b.limpia && a.papel == b.papel && a.desde == b.desde
            && a.ultimo?.codigo == b.ultimo?.codigo && a.ultimo?.fin == b.ultimo?.fin
    }

    /// The key's own edge, at `t`, with the take that is open. A press while it is already down is
    /// a release that was lost: forwarded.
    mutating func cambia(_ k: Tecla, baja: Bool, en t: TimeInterval = 0, enCurso: ModoDictado? = nil) -> [GestoDictado.Evento] {
        let era = pulsada
        if baja, let era, era != k {
            // Two lone keys at once are nobody's tap.
            let eventos = otra()
            pulsada = nil
            return eventos
        }
        pulsada = baja ? k : nil
        return baja ? alBajar(k, t, enCurso) : era == k ? alSubir(k, t, enCurso) : k.simple == .mantener ? [.suelta(.mantener)] : []
    }

    private mutating func alBajar(_ k: Tecla, _ t: TimeInterval, _ enCurso: ModoDictado?) -> [GestoDictado.Evento] {
        let segundo = ultimo.map { $0.codigo == k.codigo && t - $0.fin <= Self.entreToques } ?? false
        ultimo = nil
        limpia = true
        desde = t
        papel = .normal
        if let d = k.doble {
            if enCurso == d {
                papel = .terminaDoble
                return []
            }
            if segundo {
                papel = .empiezaDoble
                return [.pulsa(d)]
            }
        }
        return k.simple == .mantener ? [.pulsa(.mantener)] : []
    }

    private mutating func alSubir(_ k: Tecla, _ t: TimeInterval, _ enCurso: ModoDictado?) -> [GestoDictado.Evento] {
        switch papel {
        case .empiezaDoble: return k.doble.map { [.suelta($0)] } ?? []
        // Only if it is still open: the end of one that failed meanwhile must not start another.
        case .terminaDoble: return limpia && enCurso == k.doble ? k.doble.map { [.pulsa($0), .suelta($0)] } ?? [] : []
        case .normal: break
        }
        if k.doble != nil, limpia, t - desde <= Self.toque { ultimo = (k.codigo, t) }
        guard let m = k.simple else { return [] }
        if m == .mantener { return [.suelta(m)] }
        return limpia ? [.pulsa(m), .suelta(m)] : []
    }

    /// Any other key.
    mutating func otra() -> [GestoDictado.Evento] {
        limpia = false
        ultimo = nil
        guard let k = pulsada else { return [] }
        return papel == .empiezaDoble || papel == .normal && k.simple == .mantener ? [.otraTecla] : []
    }
}

/// The state of the dictation shortcuts. Pure: `DictadoSistema` feeds it the key events and turns
/// its actions into a take. While a take is open, the other shortcuts do nothing.
nonisolated struct GestoDictado: Equatable, Sendable {
    nonisolated enum Evento: Equatable, Sendable {
        case pulsa(ModoDictado), suelta(ModoDictado)
        /// Another key while the shortcut is held (right ⌥ + 2 = @): it was not for dictating.
        case otraTecla
        case escape
        /// The take ended on its own (silence, a cut, refused).
        case tomaTerminada
    }

    nonisolated enum Accion: Equatable, Sendable {
        case empieza(ModoDictado), termina, cancela
    }

    private nonisolated enum Estado: Equatable, Sendable {
        case reposo
        case grabando(ModoDictado, pulsada: Bool)
    }

    private var estado = Estado.reposo
    var enCurso: ModoDictado? { if case let .grabando(m, _) = estado { m } else { nil } }

    mutating func on(_ e: Evento) -> Accion? {
        guard case let .grabando(modo, pulsada) = estado else {
            // Releases left over from a take that already ended arrive here too: ignored.
            guard case let .pulsa(m) = e else { return nil }
            estado = .grabando(m, pulsada: true)
            return .empieza(m)
        }
        switch e {
        case .pulsa(modo):
            // Also a held key whose release was lost: pressing it again must end the take.
            estado = .reposo
            return .termina
        case .suelta(modo) where modo == .mantener:
            estado = .reposo
            return .termina
        case .suelta(modo):
            estado = .grabando(modo, pulsada: false)
            return nil
        case .otraTecla where pulsada, .escape:
            estado = .reposo
            return .cancela
        case .tomaTerminada:
            estado = .reposo
            return nil
        default:
            return nil
        }
    }
}
