import Foundation

/// What Casa says. Short and plain; no Home Assistant code reaches the screen.
nonisolated enum TextosCasa {
    private static let es = Locale(identifier: "es_ES")

    static func n(_ v: Double, decimales: Int = 1) -> String {
        v.formatted(.number.precision(.fractionLength(0...decimales)).locale(es))
    }
    static func pct(_ v: Double) -> String { n(v, decimales: 0) + " %" }
    static func grados(_ v: Double) -> String { n(v) + " °C" }

    static func lista(_ l: [String]) -> String {
        l.count > 2 ? "\(l[0]), \(l[1]) y \(l.count - 2) más" : l.joined(separator: " y ")
    }

    /// Feminine names take «Encendida»: guessed from the first word (la lámpara, la tira, la guirnalda…).
    static func femenino(_ nombre: String) -> Bool {
        let p = Dibujo.plano(nombre).split(separator: " ").first.map(String.init) ?? ""
        return p.hasSuffix("a") || ["luz", "luces", "tele", "calefaccion"].contains(p)
    }

    /// The big figure of a reading; `nil`, it has none.
    static func valor(_ d: Dibujo, _ e: Entidad) -> String? {
        switch d {
        case .termometro, .humedad, .contador, .medida, .pila, .nevera, .caja(.otro):
            guard e.conDato else { return "Sin dato" }
            guard let v = e.numero else { return nil }
            let u = e.atr.unidad ?? ""
            let dec = u == "W" || u == "%" || abs(v) >= 1000 ? 0 : abs(v) < 10 && u != "°C" ? 2 : 1
            return n(v, decimales: dec) + (u.isEmpty ? "" : " " + u)
        default: return nil
        }
    }

    /// What it is doing, under its name.
    static func estado(_ d: Dibujo, _ e: Entidad) -> String {
        guard e.responde else { return "No responde" }
        let fem = femenino(e.nombre)
        let encendido = e.encendida ? (fem ? "Encendida" : "Encendido") : (fem ? "Apagada" : "Apagado")
        switch d {
        case .luz:
            guard e.conDato else { return "Sin dato" }
            return e.encendida && e.regulable ? brillo(e) + (tono(e).map { ", " + $0 } ?? "") : encendido
        case .clima:
            guard e.conDato else { return "Sin dato" }
            if !e.encendida { return "Apagado" }
            switch trabaja(e) {
            case .calienta: return "Calentando"
            case .enfria: return "Enfriando"
            case .otra(let t): return t
            case .nada:
                if e.atr.temperatura == nil { return "Objetivo sin dato" }
                return e.atr.temperaturaAhora == nil ? "Encendido" : "En su punto"
            }
        case .persiana, .caja(.valvula):
            switch e.estado {
            case "opening": return d == .persiana ? "Subiendo" : "Abriendo"
            case "closing": return d == .persiana ? "Bajando" : "Cerrando"
            default: break
            }
            guard e.conDato || e.atr.posicion != nil else { return "Sin dato" }
            if let p = e.atr.posicion, p > 0, p < 100 { return "Abierta al \(pct(p))" }
            return e.estado == "closed" || e.atr.posicion == 0 ? "Cerrada" : "Abierta"
        case .tele, .altavoz:
            guard e.conDato else { return "Sin dato" }
            if !e.encendida { return fem ? "Apagada" : "Apagado" }
            let q = switch e.estado { case "playing": "Suena"; case "paused": "En pausa"; case "buffering": "Cargando"; default: fem ? "Encendida" : "Encendido" }
            if e.atr.mudo == true { return q + ", en silencio" }
            return q + (e.atr.volumen.map { ", volumen " + pct($0 * 100) } ?? "")
        case .robot:
            return ["docked": "En la base", "cleaning": "Limpiando", "paused": "En pausa", "returning": "Volviendo a la base", "idle": "Parada",
                    "error": "Atascada: necesita ayuda"][e.estado ?? ""] ?? "Sin dato"
        case .ventilador:
            guard e.conDato else { return "Sin dato" }
            return e.encendida && e.atr.porcentaje != nil ? "Al " + pct(e.atr.porcentaje ?? 0) : encendido
        case .cerradura:
            return ["locked": "Cerrada con pestillo", "unlocked": "Sin pestillo", "open": "Abierta", "locking": "Cerrando", "unlocking": "Abriendo",
                    "opening": "Abriendo", "jammed": "Atascada: revísala"][e.estado ?? ""] ?? "Sin dato"
        case .alarma:
            return ["disarmed": "Desarmada", "armed_home": "Armada en casa", "armed_away": "Armada fuera", "armed_night": "Armada de noche",
                    "armed_vacation": "Armada de vacaciones", "armed_custom_bypass": "Armada", "arming": "Armándose", "pending": "Esperando la clave",
                    "triggered": "Ha saltado"][e.estado ?? ""] ?? "Sin dato"
        case .puerta: return e.conDato ? (e.estado == "on" ? "Abierta" : "Cerrada") : "Sin dato"
        case .camara: return ["recording": "Grabando", "streaming": "Emitiendo", "idle": "En espera", "off": "Apagada"][e.estado ?? ""] ?? "Encendida"
        case .enchufe, .interruptor: return e.conDato ? encendido : "Sin dato"
        case .movimiento: return e.conDato ? (e.estado == "on" ? "Hay movimiento" : "Sin movimiento") : "Sin dato"
        case .fuga:
            guard e.conDato else { return "Sin dato" }
            let que = ["smoke": "humo", "gas": "gas", "carbon_monoxide": "monóxido"][e.clase ?? ""]
            if e.estado == "on" { return que.map { "¡Hay \($0)!" } ?? "¡Hay agua!" }
            return que.map { "Sin \($0)" } ?? "Sin fugas"
        case .persona:
            switch e.estado {
            case "home", "on": return "En casa"
            case "not_home", "off": return "Fuera"
            case let z? where e.conDato: return z
            default: return "Sin dato"
            }
        case .lavadora:
            guard e.conDato else { return "Sin dato" }
            return e.estado == "on" ? "En marcha" : e.estado == "off" ? "Parada" : generico(e)
        case .pila where e.numero == nil: return e.conDato ? (e.estado == "on" ? "Baja" : "Bien") : "Sin dato"
        case .termometro, .humedad, .contador, .medida, .pila, .nevera: return ""
        case .caja(let c):
            switch c {
            case .sirena: return e.encendida ? "Sonando" : "Callada"
            case .boton, .guion: return e.estado == "on" ? "En marcha" : ultimaVez(e)
            default: return e.numero != nil || !e.conDato ? "" : generico(e)
            }
        }
    }

    private static func generico(_ e: Entidad) -> String {
        ["on": "Activo", "off": "Inactivo", "open": "Abierto", "closed": "Cerrado", "idle": "En espera", "home": "En casa", "not_home": "Fuera",
         "active": "En marcha", "paused": "En pausa"][e.estado ?? ""] ?? fecha(e.estado).map { cuando($0) } ?? e.estado ?? "Sin dato"
    }

    /// A button's or a script's state is when it was last used, or nothing.
    private static func ultimaVez(_ e: Entidad) -> String { fecha(e.estado).map { "Usado " + cuando($0) } ?? "Listo" }

    static func brillo(_ e: Entidad) -> String { e.brilloPct.map(pct) ?? "Brillo sin dato" }
    static func tono(_ e: Entidad) -> String? {
        if e.enColor, let c = e.atr.rgb {
            let (t, v) = ColorLuz.tonoViveza(c)
            return v < 0.12 ? "blanca" : ColorLuz.nombre(tono: t)
        }
        guard e.conBlanco, let k = e.atr.kelvin else { return nil }
        return ColorLuz.nombre(kelvin: k)
    }

    enum Trabajo: Equatable { case calienta, enfria, nada, otra(String) }

    /// What the climate says it does; if it does not say, from where it is and where it should be.
    static func trabaja(_ e: Entidad) -> Trabajo {
        switch e.atr.haciendo {
        case "heating", "preheating": return .calienta
        case "cooling": return .enfria
        case "drying": return .otra("Secando")
        case "fan": return .otra("Ventilando")
        case "idle", "off": return .nada
        default: break
        }
        guard let a = e.atr.temperaturaAhora, let o = e.atr.temperatura else { return .nada }
        if e.estado == "heat", a < o { return .calienta }
        if e.estado == "cool", a > o { return .enfria }
        return .nada
    }

    static func modoClima(_ m: String) -> String {
        ["heat": "Calor", "cool": "Frío", "heat_cool": "Automático", "auto": "Programa", "dry": "Secar", "fan_only": "Ventilar", "off": "Apagado"][m] ?? m
    }

    // MARK: When

    static func fecha(_ t: String?) -> Date? {
        guard let t, t.count >= 19, t.contains("T") else { return nil }
        // Python writes microseconds, which ISO8601FormatStyle does not read: cut them off.
        let sin = t.replacing(/\.\d+/, with: "")
        return try? Date(sin, strategy: .iso8601)
    }

    static func cuando(_ d: Date, ahora: Date = Date()) -> String {
        let hora = d.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute().locale(es))
        let c = Calendar.current
        if c.isDate(d, inSameDayAs: ahora) { return "a las \(hora)" }
        if let ayer = c.date(byAdding: .day, value: -1, to: ahora), c.isDate(d, inSameDayAs: ayer) { return "ayer a las \(hora)" }
        return "el " + d.formatted(.dateTime.day().month(.wide).locale(es))
    }

    static func desde(_ e: Entidad, ahora: Date = Date()) -> String? {
        fecha(e.cambio).map { d in
            let t = cuando(d, ahora: ahora)
            return "Así desde " + (t.hasPrefix("a las") ? String(t.dropFirst(2)) : t)
        }
    }

    // MARK: The whole house

    static func noResponden(_ r: ResumenCasa, nombre: (String) -> String?) -> String? {
        switch r.malos.count {
        case 0: nil
        case 1: "\(nombre(r.malos[0]) ?? "Un aparato") no responde"
        default: "\(r.malos.count) no responden"
        }
    }
    static func luces(_ n: Int) -> String { n == 0 ? "Ninguna luz encendida" : n == 1 ? "1 luz encendida" : "\(n) luces encendidas" }

    static func sala(_ s: ResumenCasa.Sala) -> String {
        [s.malos > 0 ? "\(s.malos) sin responder" : nil,
         s.abiertos.isEmpty ? nil : s.abiertos.count == 1 ? "1 abierta" : "\(s.abiertos.count) abiertas",
         s.luces > 0 ? luces(s.luces) : "todo apagado"].compactMap { $0 }.joined(separator: ", ")
    }

    /// Why there is no house to show, or why what shows may be old.
    static func sinCasa(_ ha: String?) -> String {
        switch ha {
        case "disabled": "El interruptor de Fogar está apagado en Home Assistant. La casa vuelve cuando se encienda allí."
        case "auth_invalid": "Home Assistant ya no acepta a Fogar. Hay que volver a unirlos."
        default: "Fogar no llega a Home Assistant. La casa aparece aquí en cuanto se conecte."
        }
    }
}
