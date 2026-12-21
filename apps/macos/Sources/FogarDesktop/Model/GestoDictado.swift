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

/// A modifier key alone as a shortcut. Held to dictate, it acts at once. For the tap modes it acts
/// on its release, and only if no other key came in between: typing @ with right ⌥ + 2 neither
/// starts a take nor ends one.
nonisolated struct TeclaSuelta: Equatable, Sendable {
    private var pulsada: ModoDictado?
    private var limpia = false

    /// The key's own edge. A press while it is already down is a release that was lost: forwarded.
    mutating func cambia(_ m: ModoDictado, baja: Bool) -> [GestoDictado.Evento] {
        let era = pulsada
        if baja, let era, era != m {
            // Two lone keys at once are nobody's tap.
            let eventos = otra()
            pulsada = nil
            return eventos
        }
        pulsada = baja ? m : nil
        if m == .mantener { return [baja ? .pulsa(m) : .suelta(m)] }
        if baja { limpia = true }
        return !baja && era == m && limpia ? [.pulsa(m), .suelta(m)] : []
    }

    /// Any other key.
    mutating func otra() -> [GestoDictado.Evento] {
        limpia = false
        return pulsada == .mantener ? [.otraTecla] : []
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
