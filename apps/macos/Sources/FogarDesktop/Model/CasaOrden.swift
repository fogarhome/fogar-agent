import Foundation

/// One action of the gateway's catalogue (`services/ha/actions.py`) with its parameters.
nonisolated struct Orden: Equatable, Sendable {
    enum Valor: Equatable, Sendable { case entero(Int), numero(Double), si(Bool), texto(String), rgb([Int]) }
    let accion: String
    var params: [String: Valor] = [:]

    /// The body is strict: no other key, and integers where the catalogue wants them.
    func cuerpo(confirmado: Bool) -> [String: Any] {
        var c: [String: Any] = ["action": accion]
        if !params.isEmpty {
            c["params"] = params.mapValues { v -> Any in
                switch v {
                case .entero(let n): n
                case .numero(let n): n
                case .si(let b): b
                case .texto(let t): t
                case .rgb(let l): l
                }
            }
        }
        if confirmado { c["confirm"] = true }
        return c
    }

    /// The newer one leaves nothing of the older: the same action on the same things. White and colour
    /// are one thing, a light has one or the other.
    func mismaClase(_ o: Orden) -> Bool {
        func claves(_ o: Orden) -> Set<String> { Set(o.params.keys.map { $0 == "rgb_color" ? "color_temp_kelvin" : $0 }) }
        return accion == o.accion && claves(self) == claves(o)
    }

    // MARK: Building them

    /// 0 turns it off: Home Assistant would do the same, but then the state says so.
    static func brillo(_ pct: Double) -> Orden {
        let n = Int(pct.rounded().acotado(0, 100))
        return n == 0 ? Orden(accion: "turn_off") : Orden(accion: "turn_on", params: ["brightness_pct": .entero(n)])
    }

    static func blanco(_ k: Double, _ e: Entidad) -> Orden {
        let r = e.rangoKelvin
        return Orden(accion: "turn_on", params: ["color_temp_kelvin": .entero(Int(k.rounded().acotado(r.lowerBound, r.upperBound)))])
    }

    static func color(tono: Double, viveza: Double) -> Orden {
        Orden(accion: "turn_on", params: ["rgb_color": .rgb(ColorLuz.rgb(tono: tono, viveza: viveza).map { Int(($0 * 255).rounded()) })])
    }

    static func temperatura(_ t: Double, _ e: Entidad) -> Orden {
        let r = e.rangoTemperatura, p = e.pasoTemperatura
        // Rounded again: 0.1 steps leave tails (21.700000000000003).
        let v = ((((t - r.lowerBound) / p).rounded() * p + r.lowerBound) * 100).rounded() / 100
        return Orden(accion: "set_temperature", params: ["temperature": .numero(v.acotado(r.lowerBound, r.upperBound))])
    }

    static func modoClima(_ m: String) -> Orden { Orden(accion: "set_hvac_mode", params: ["hvac_mode": .texto(m)]) }
    static func posicion(_ p: Double, valvula: Bool = false) -> Orden {
        Orden(accion: valvula ? "set_valve_position" : "set_cover_position", params: ["position": .entero(Int(p.rounded().acotado(0, 100)))])
    }
    static func velocidad(_ p: Double) -> Orden {
        let n = Int(p.rounded().acotado(0, 100))
        return n == 0 ? Orden(accion: "turn_off") : Orden(accion: "set_percentage", params: ["percentage": .entero(n)])
    }
    static func volumen(_ pct: Double) -> Orden {
        Orden(accion: "volume_set", params: ["volume_level": .numero(pct.rounded().acotado(0, 100) / 100)])
    }
    static func silencio(_ si: Bool) -> Orden { Orden(accion: "volume_mute", params: ["is_volume_muted": .si(si)]) }

    /// The orders that leave a light as it was.
    static func volverA(_ e: Entidad) -> Orden {
        guard e.encendida else { return Orden(accion: "turn_off") }
        var o = Orden(accion: "turn_on")
        if e.regulable, let b = e.brilloPct { o.params["brightness_pct"] = .entero(Int(b)) }
        if e.enColor, let c = e.atr.rgb { o.params["rgb_color"] = .rgb(c.map { Int($0) }) }
        else if e.atr.modoColor == "color_temp", let k = e.atr.kelvin { o.params["color_temp_kelvin"] = .entero(Int(k)) }
        return o
    }

    // MARK: What it leaves

    /// The entity as it should be once this is done: what the card shows meanwhile.
    func aplicada(a e: Entidad) -> Entidad {
        var e = e
        for (k, v) in params {
            switch (k, v) {
            case ("brightness_pct", .entero(let n)): e.atr.brillo = Double(n) * 2.55
            case ("color_temp_kelvin", .entero(let n)): e.atr.kelvin = Double(n); e.atr.modoColor = "color_temp"
            case ("rgb_color", .rgb(let c)): e.atr.rgb = c.map(Double.init); e.atr.modoColor = "rgb"
            case ("temperature", .numero(let n)): e.atr.temperatura = n
            case ("hvac_mode", .texto(let m)): e.estado = m; e.atr.haciendo = nil
            case ("position", .entero(let n)): e.atr.posicion = Double(n)
            case ("percentage", .entero(let n)): e.atr.porcentaje = Double(n); e.estado = "on"
            case ("volume_level", .numero(let n)): e.atr.volumen = n
            case ("is_volume_muted", .si(let b)): e.atr.mudo = b
            default: break
            }
        }
        switch (e.dominio, accion) {
        case ("climate", "turn_off"): e.estado = "off"
        case ("scene", _), ("script", _), ("button", _), ("input_button", _), ("climate", _): break
        case (_, "turn_on"): e.estado = "on"
        case (_, "turn_off"): e.estado = "off"
        case (_, "open_cover"), (_, "open_valve"): if e.atr.posicion != nil { e.atr.posicion = 100 }; e.estado = "open"
        case (_, "close_cover"), (_, "close_valve"): if e.atr.posicion != nil { e.atr.posicion = 0 }; e.estado = "closed"
        case (_, "media_play"): e.estado = "playing"
        case (_, "media_pause"): e.estado = "paused"
        case (_, "media_stop"): e.estado = "idle"
        case (_, "lock"): e.estado = "locked"
        case (_, "unlock"), (_, "open"): e.estado = "unlocked"
        case (_, "alarm_arm_home"): e.estado = "armed_home"
        case (_, "alarm_arm_away"): e.estado = "armed_away"
        case (_, "alarm_arm_night"): e.estado = "armed_night"
        case (_, "alarm_disarm"): e.estado = "disarmed"
        case (_, "start"): e.estado = "cleaning"
        case (_, "pause"): e.estado = "paused"
        case (_, "stop"): e.estado = "idle"
        case (_, "return_to_base"): e.estado = "returning"
        default: break
        }
        return e
    }
}

nonisolated extension Entidad {
    /// The house got to what was asked, give or take its own rounding.
    func cumple(_ p: Entidad) -> Bool {
        func cerca(_ a: Double?, _ b: Double?, _ d: Double) -> Bool {
            guard let b else { return true }
            guard let a else { return false }
            return abs(a - b) <= d
        }
        if dominio == "cover" || dominio == "valve", p.atr.posicion != nil { return cerca(atr.posicion, p.atr.posicion, 2) }
        if dominio == "vacuum", p.estado == "returning", estado == "docked" { return true }
        if dominio == "light", p.estado == "off" { return estado == "off" }
        guard estado == p.estado else { return false }
        let colorIgual = p.enColor ? enColor && zip(atr.rgb ?? [], p.atr.rgb ?? []).allSatisfy { abs($0 - $1) <= 12 }
            : p.atr.modoColor != "color_temp" || cerca(atr.kelvin, p.atr.kelvin, 80)
        return colorIgual && cerca(atr.brillo, p.atr.brillo, 5) && cerca(atr.temperatura, p.atr.temperatura, 0.05)
            && cerca(atr.porcentaje, p.atr.porcentaje, 3) && cerca(atr.volumen, p.atr.volumen, 0.02)
            && (p.atr.mudo == nil || atr.mudo == p.atr.mudo)
    }

    // MARK: Reading it

    var esLuz: Bool { dominio == "light" }
    var encendida: Bool {
        guard conDato else { return false }
        switch dominio {
        case "media_player": return estado != "off" && estado != "standby"
        case "climate": return estado != "off"
        case "siren", "light", "switch", "fan", "input_boolean", "binary_sensor": return estado == "on"
        default: return estado != "off"
        }
    }
    var regulable: Bool { atr.modosColor.contains { $0 != "onoff" } }
    var conBlanco: Bool { atr.modosColor.contains("color_temp") }
    var conColor: Bool { atr.modosColor.contains(where: Self.modosDeColor.contains) }
    var enColor: Bool { atr.rgb != nil && Self.modosDeColor.contains(atr.modoColor ?? "") }
    private static let modosDeColor: Set = ["rgb", "rgbw", "rgbww", "hs", "xy"]
    /// 1…100 while on (a lamp at 1/255 is still on).
    var brilloPct: Double? { atr.brillo.map { max(encendida ? 1 : 0, ($0 / 2.55).rounded()) } }
    /// The gateway's own limits for a light that does not publish them.
    var rangoKelvin: ClosedRange<Double> { Self.rango(atr.kelvinMin, atr.kelvinMax, 2000...6535) }
    var rangoTemperatura: ClosedRange<Double> { Self.rango(atr.temperaturaMin, atr.temperaturaMax, 5...35) }
    var pasoTemperatura: Double { atr.paso.flatMap { $0 > 0 ? $0 : nil } ?? 0.5 }

    private static func rango(_ a: Double?, _ b: Double?, _ d: ClosedRange<Double>) -> ClosedRange<Double> {
        if let a, let b, a < b { a...b } else { d }
    }
}

nonisolated extension Comparable {
    func acotado(_ a: Self, _ b: Self) -> Self { min(b, max(a, self)) }
}
