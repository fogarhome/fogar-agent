import FogarWire
import Foundation

/// Timers, reminders, and their alerts and the orders'.
extension Textos {
    static let posponer = "Posponer 10 minutos"
    /// «Hecho» under an order that failed would say that it was done.
    static func visto(_ a: WireAlert) -> String { a.kind == .order ? "Visto" : "Hecho" }
    static let continuar = "Continuar"
    static let noContinuar = "No continuar"
    static let avisosVacio = "No hay avisos, temporizadores ni recordatorios."
    static let avisosVacioPista = "Pídele uno a Fogar: «avísame en 10 minutos»."

    /// What the alert says.
    static func texto(_ a: WireAlert) -> String {
        if let t = limpio(a.text) { return t }
        return switch a.kind {
        case .timer: "Ha terminado el temporizador"
        case .reminder: "Tienes un recordatorio"
        case .order: "Un encargo tuyo"
        }
    }

    /// How an order ended and what to do about it; `nil`: not an order's.
    static func estado(_ a: WireAlert) -> String? {
        guard a.kind == .order else { return nil }
        return switch a.outcome {
        case .done: "Ya está. El resultado está en su chat."
        case .failed: "No se ha podido terminar." + (a.conversation == nil ? "" : " Mira en su chat hasta dónde llegó.")
        case .unconfirmed: "Se cortó a medias y no se sabe si llegó a hacerlo. Compruébalo en su chat."
        case .waiting: "Necesita tu permiso. Si continúas, te lo pedirá en su chat; si no, esta vez no se hará."
        case .paused: "Está en pausa: ha perdido un permiso o un acceso que necesita."
        case .limit: "Hoy no se ha hecho: tus encargos ya han llegado al máximo del día."
        case nil: a.conversation == nil ? "Ha terminado." : "Mira en su chat cómo ha ido."
        }
    }

    /// A timer's or reminder's name in the list.
    static func texto(_ a: WireAutomation) -> String {
        limpio(a.text) ?? (a.kind == .timer ? "Temporizador" : "Recordatorio")
    }

    private static func limpio(_ s: String?) -> String? {
        s.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// What it is, and whose when it is the home's.
    static func tipo(_ a: WireAlert) -> String {
        let que = switch a.kind {
        case .timer: "Temporizador"
        case .reminder: "Recordatorio"
        case .order: "Encargo"
        }
        return que + (a.home ? " para la casa" : "")
    }

    /// The line over a floating alert; a late one says when it was.
    static func cabecera(_ a: WireAlert, ahora: Date, zona: TimeZone = .current) -> String {
        guard a.late else { return tipo(a) }
        // The time an order says is when it ended.
        if a.kind == .order { return detalle(a, ahora: ahora, zona: zona) }
        return "\(tipo(a)) · era \(momento(Date(ms: a.due_ms), ahora: ahora, zona: zona))"
    }

    /// The line under a pending alert in the list: always with its time.
    static func detalle(_ a: WireAlert, ahora: Date, zona: TimeZone = .current) -> String {
        "\(tipo(a)) · \(momento(Date(ms: a.due_ms), ahora: ahora, zona: zona))"
    }

    /// For VoiceOver, when the panel appears.
    static func anuncio(_ a: WireAlert, ahora: Date) -> String {
        "\(cabecera(a, ahora: ahora)). \([texto(a), estado(a)].compactMap(\.self).joined(separator: ". "))"
    }

    static func masEsperan(_ n: Int) -> String { n == 1 ? "1 más espera" : "\(n) más esperan" }

    /// The quiet note on an alert whose voice could not play.
    static func vozAviso(_ e: WireListenState) -> String? {
        e == .unavailable ? "No se puede escuchar este aviso" : escucha(e)
    }

    /// «a las 18:05» today; other days, with the day.
    static func momento(_ d: Date, ahora: Date, zona: TimeZone = .current) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = zona
        let c = cal.dateComponents([.hour, .minute, .weekday], from: d)
        let hora = c.hour ?? 0
        let aLas = "\(hora == 1 ? "a la" : "a las") \(hora):\(String(format: "%02d", c.minute ?? 0))"
        let dias = cal.dateComponents([.day], from: cal.startOfDay(for: ahora), to: cal.startOfDay(for: d)).day ?? 0
        switch dias {
        case 0: return aLas
        case 1: return "mañana \(aLas)"
        case -1: return "ayer \(aLas)"
        case 2...6: return "el \(["domingo", "lunes", "martes", "miércoles", "jueves", "viernes", "sábado"][(c.weekday ?? 1) - 1]) \(aLas)"
        default: return "el \(dia(d, zona: zona)) \(aLas)"
        }
    }

    /// The days a reminder repeats, Monday first; `nil`: once.
    static func repite(_ dias: [WireWeekday]) -> String? {
        let semana: [WireWeekday] = [.mon, .tue, .wed, .thu, .fri, .sat, .sun]
        let nombres = ["lunes", "martes", "miércoles", "jueves", "viernes", "sábados", "domingos"]
        let i = semana.indices.filter { dias.contains(semana[$0]) }
        switch i {
        case []: return nil
        case Array(0...6): return "todos los días"
        case Array(0...4): return "de lunes a viernes"
        case [5, 6]: return "los fines de semana"
        default:
            let n = i.map { nombres[$0] }
            return "los " + (n.count == 1 ? n[0] : n.dropLast().joined(separator: ", ") + " y " + n[n.count - 1])
        }
    }

    /// «Mañana a las 8:30 · de lunes a viernes · para la casa».
    static func cuando(_ a: WireAutomation, ahora: Date, zona: TimeZone = .current) -> String {
        let m = momento(Date(ms: a.next_ms), ahora: ahora, zona: zona)
        return [m.prefix(1).uppercased() + m.dropFirst(), repite(a.days), a.home ? "para la casa" : nil]
            .compactMap(\.self).joined(separator: " · ")
    }

    /// «4:05», «1:02:05»; at zero, until its alert arrives, «Terminando…».
    static func cuentaAtras(_ fin: Date, ahora: Date) -> String {
        let s = Int(fin.timeIntervalSince(ahora).rounded(.up))
        if s <= 0 { return "Terminando…" }
        return s < 3600 ? String(format: "%d:%02d", s / 60, s % 60)
            : String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }

    /// The same for VoiceOver, without seconds past the first minute.
    static func quedan(_ fin: Date, ahora: Date) -> String {
        let s = Int(fin.timeIntervalSince(ahora).rounded(.up))
        if s <= 0 { return "Terminando" }
        if s < 60 { return s == 1 ? "queda 1 segundo" : "quedan \(s) segundos" }
        let h = s / 3600, m = s / 60 % 60
        let partes = [h == 0 ? nil : h == 1 ? "1 hora" : "\(h) horas", m == 0 ? nil : m == 1 ? "1 minuto" : "\(m) minutos"]
            .compactMap(\.self).joined(separator: " y ")
        return (h + m == 1 ? "queda " : "quedan ") + partes
    }
}
