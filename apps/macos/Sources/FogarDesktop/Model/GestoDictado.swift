import Foundation

/// The dictation key's three gestures, as in Wispr Flow (spec S10, Sito 2026-12-17). Recording
/// starts on the first press, before the gesture is known, so the first word is never lost:
/// - hold (≥ `mantener`): records while held, releasing ends it;
/// - one tap: the take ends by itself on silence (the core decides: `auto`);
/// - two taps (the second within `doble`): hands free until the key is pressed again.
/// Esc cancels; another key pressed while the key is held (⌥2 = @) cancels quietly.
/// Pure: the OS key monitor feeds it events, the caller turns its actions into IPC.
nonisolated struct GestoDictado: Equatable, Sendable {
    nonisolated enum Evento: Equatable, Sendable {
        case pulsa, suelta, otraTecla, escape
        /// The take ended on its own (silence, a cut, refused): back to idle.
        case tomaTerminada
    }

    /// How the core ends the take; it changes while recording as the gesture becomes known.
    nonisolated enum Modo: Equatable, Sendable { case mantener, auto, manosLibres }

    nonisolated enum Accion: Equatable, Sendable {
        case empieza(Modo)
        case cambia(Modo)
        case termina
        case cancela
    }

    private nonisolated enum Estado: Equatable, Sendable {
        case reposo
        case pulsada(desde: TimeInterval)
        case auto(soltadaEn: TimeInterval)
        case manosLibresPulsada
        case manosLibres
        /// The take is over but the key is still down: its release does nothing.
        case tragaSuelta
    }

    var mantener: TimeInterval = 0.3
    var doble: TimeInterval = 0.35
    private var estado = Estado.reposo

    var grabando: Bool {
        switch estado {
        case .reposo, .tragaSuelta: false
        default: true
        }
    }

    /// `t`: monotonic seconds of the event (the key event's own timestamp).
    mutating func on(_ e: Evento, at t: TimeInterval) -> Accion? {
        switch (estado, e) {
        case (.reposo, .pulsa):
            estado = .pulsada(desde: t)
            return .empieza(.mantener)
        case let (.pulsada(desde), .suelta):
            if t - desde >= mantener {
                estado = .reposo
                return .termina
            }
            // A tap: auto at once (its silence wait is longer than `doble`, so no timer needed).
            estado = .auto(soltadaEn: t)
            return .cambia(.auto)
        case let (.auto(soltadaEn), .pulsa):
            if t - soltadaEn <= doble {
                estado = .manosLibresPulsada
                return .cambia(.manosLibres)
            }
            estado = .tragaSuelta
            return .termina
        case (.manosLibresPulsada, .suelta):
            estado = .manosLibres
            return nil
        case (.manosLibres, .pulsa):
            estado = .tragaSuelta
            return .termina
        case (.tragaSuelta, .suelta):
            estado = .reposo
            return nil
        case (.pulsada, .otraTecla), (.manosLibresPulsada, .otraTecla):
            estado = .tragaSuelta
            return .cancela
        case (.reposo, .escape), (.tragaSuelta, .escape):
            return nil
        case (.pulsada, .escape), (.manosLibresPulsada, .escape):
            estado = .tragaSuelta
            return .cancela
        case (_, .escape):
            estado = .reposo
            return .cancela
        case (.pulsada, .tomaTerminada), (.manosLibresPulsada, .tomaTerminada):
            estado = .tragaSuelta
            return nil
        case (_, .tomaTerminada):
            if estado != .tragaSuelta { estado = .reposo }
            return nil
        default:
            return nil
        }
    }
}
