import FogarWire
import Foundation

/// An invented house that behaves like the gateway's (`/home/ha/*`): the whole photo, changes that
/// come by themselves, orders that move it, and the answers that go wrong.
struct CasaSimulada: AreaSimulada {
    struct Cosa: Sendable {
        let id: String, nombre: String
        // On lines of their own: only then does the initializer give them a default.
        var clase: String?
        var area: String?
        var aparato: String?
        var estado: String
        var atr: [String: any Sendable] = [:]
        /// `blocked`, `all_delicate`, `everyday` or one nobody knows; `nil`, the catalog decides.
        var politica: String?
        /// The catalog does not know what it does: it asks until someone says.
        var duda = false
        var categoria: String?
        var cambio = Date()
        var dominio: String { String(id.prefix { $0 != "." }) }

        var json: [String: Any] {
            var j: [String: Any] = ["entity_id": id, "name": nombre, "domain": dominio, "labels": [String](), "aliases": [String](), "exposed": true,
                                    "hidden": false, "state": estado, "last_changed": CasaSimulada.fecha(cambio), "attributes": atr as [String: Any]]
            j["device_class"] = clase
            j["area_id"] = area
            j["device_id"] = aparato
            j["entity_category"] = categoria
            return j
        }
    }

    enum Modo: String { case rica, enorme, vacia, sinha, cargando }

    private let modo: Modo
    private(set) var cosas: [Cosa]
    /// Where each moving cover is going.
    private var destinos: [String: Int] = [:]
    /// Changed since the last beat.
    private var sucias: [String] = []
    private var pulso = 0
    /// Kept for devices that are gone.
    private var sueltas = ["light.lampara_vieja": "all_delicate", "switch.estufa_vieja": "de_otra_version"]
    private var hechos: [Hecho]
    private struct Hecho: Sendable {
        let id: Int, at: Date, cosa: String, accion: String, como: String
        var motivo: String?
        /// `nil`: the gateway itself.
        var desde: String? = "MacBook Air de Sito"
        var quien: String? = "Sito"
        var json: [String: Any] {
            ["id": id, "at": CasaSimulada.fecha(at), "entity_id": cosa, "action": accion, "outcome": como, "reason": motivo ?? NSNull(),
             "actor": desde == nil ? "machine" : "device", "device": desde.map { ["id": "d-1", "name": $0] } ?? NSNull(), "user": quien.map { ["id": "u-1", "name": $0] } ?? NSNull()]
        }
    }

    /// `FOGAR_CASA=enorme|vacia|sinha|cargando` picks another house for the stand-in.
    init(_ modo: Modo? = nil) {
        let m = modo ?? ProcessInfo.processInfo.environment["FOGAR_CASA"].flatMap(Modo.init) ?? .rica
        self.modo = m
        cosas = m == .vacia ? [] : m == .enorme ? Self.enorme() : Self.rica()
        hechos = m == .vacia ? [] : Self.pasado()
    }

    static func fecha(_ d: Date) -> String { d.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .colon)) }

    // MARK: The stream

    func apertura() -> String {
        let ha = switch modo { case .sinha: "disconnected"; case .cargando: "syncing"; default: "ready" }
        let estado = "retry: 1000\n\n" + Self.suceso(["type": "status", "status": ha, "synced_at": Self.fecha(Date())])
        return modo == .sinha || modo == .cargando ? estado : estado + Self.suceso(foto)
    }

    private var foto: [String: Any] {
        ["type": "snapshot", "as_of": Self.fecha(Date()),
         "floors": [["floor_id": "alta", "name": "Planta alta", "level": 1], ["floor_id": "baja", "name": "Planta baja", "level": 0]],
         "areas": (modo == .vacia ? [] : Self.areas).map { ["area_id": $0.0, "name": $0.1, "floor_id": $0.2] },
         "devices": [[String: Any]](), "labels": [[String: Any]](), "entities": cosas.map(\.json)]
    }

    private static func suceso(_ j: [String: Any]) -> String {
        "data: " + ((try? JSONSerialization.data(withJSONObject: j)).map { String(decoding: $0, as: UTF8.self) } ?? "{}") + "\n\n"
    }

    /// One second of the house.
    mutating func latido() -> String? {
        pulso += 1
        let vatios = String(1700 + (pulso * 37) % 300)
        for (id, a) in destinos.sorted(by: { $0.key < $1.key }) {
            cambiar(id) { c in
                let p = c.atr["current_position"] as? Int ?? 0, q = a > p ? min(a, p + 12) : max(a, p - 12)
                c.atr["current_position"] = q
                c.estado = q == a ? (q == 0 ? "closed" : "open") : a > p ? "opening" : "closing"
            }
            if cosas.first(where: { $0.id == id })?.atr["current_position"] as? Int == a { destinos[id] = nil }
        }
        if pulso % 5 == 0 { cambiar("sensor.contador") { $0.estado = vatios } }
        if pulso % 9 == 0 { cambiar("binary_sensor.pasillo") { $0.estado = $0.estado == "on" ? "off" : "on" } }
        if pulso % 14 == 0 { cambiar("sensor.temperatura_salon") { $0.estado = $0.estado == "21.4" ? "21.5" : "21.4" } }
        defer { sucias = [] }
        let t = sucias.compactMap { id in cosas.first { $0.id == id } }.map {
            Self.suceso(["type": "state", "entity_id": $0.id, "state": $0.estado, "last_changed": Self.fecha($0.cambio), "attributes": $0.atr as [String: Any]])
        }.joined()
        return t.isEmpty ? (pulso % 10 == 0 ? ": ping\n\n" : nil) : t
    }

    private mutating func cambiar(_ id: String, _ f: (inout Cosa) -> Void) {
        guard let i = cosas.firstIndex(where: { $0.id == id }) else { return }
        f(&cosas[i])
        cosas[i].cambio = Date()
        if !sucias.contains(id) { sucias.append(id) }
    }

    // MARK: Orders

    mutating func responder(_ op: WireGatewayOp, id: String?, cuerpo: [String: Any]) -> RespuestaSimulada? {
        switch op {
        case .houseControls:
            if modo == .sinha || modo == .cargando { return Self.no(503, "ha_unavailable") }
            return RespuestaSimulada(200, ["entities": Dictionary(uniqueKeysWithValues: cosas.map { ($0.id, Self.controles($0)) })])
        case .houseAction:
            let r = actuar(id ?? "", cuerpo)
            apuntar(id ?? "", cuerpo["action"] as? String ?? "", r)
            return r
        case .housePolicies: return politicas()
        default: return gestion(op.rawValue, id: id, cuerpo: cuerpo)
        }
    }

    // shortcut: by name; the cases themselves once marco/rust brings them.
    mutating func gestion(_ op: String, id: String?, cuerpo: [String: Any]) -> RespuestaSimulada? {
        switch op {
        case "house_policy_set": return clasificar(id ?? "", cuerpo["mode"] as? String)
        case "house_policy_delete": return clasificar(id ?? "", nil)
        case "house_activity":
            let l = hechos.reversed().filter { h in id.flatMap(Int.init).map { h.id < $0 } ?? true }.prefix(30)
            return RespuestaSimulada(200, ["actions": l.map(\.json)])
        default: return nil
        }
    }

    private static let conocidas = ["everyday", "all_delicate", "blocked"]
    /// What could be a door or a heater for all Fogar knows can be told to be everyday.
    private static func clasificable(_ c: Cosa) -> Bool { c.duda || ["switch", "script", "button", "scene"].contains(c.dominio) }

    private func politicas() -> RespuestaSimulada {
        if modo == .sinha || modo == .cargando { return Self.no(503, "ha_unavailable") }
        let todas = cosas.compactMap { c in c.politica.map { (c.id, $0) } } + sueltas.sorted { $0.key < $1.key }
        return RespuestaSimulada(200, [
            "policies": todas.map { ["entity_id": $0.0, "mode": $0.1, "known": Self.conocidas.contains($0.1), "updated_at": Self.fecha(Date()), "updated_by_actor": "device",
                                     "updated_by": ["id": "u-1", "name": "Sito"]] as [String: Any] },
            "classifiable": cosas.filter(Self.clasificable).map(\.id), "unclassified": cosas.filter { $0.duda && $0.politica == nil }.map(\.id),
        ])
    }

    private mutating func clasificar(_ id: String, _ m: String?) -> RespuestaSimulada {
        if m == nil, sueltas.removeValue(forKey: id) != nil { return RespuestaSimulada(204) }
        guard let i = cosas.firstIndex(where: { $0.id == id }) else { return Self.no(404, "entity_not_found") }
        if let m, !Self.conocidas.contains(m) { return Self.no(422, "invalid_params") }
        if m == "everyday", !Self.clasificable(cosas[i]) { return Self.no(422, "not_classifiable") }
        cosas[i].politica = m
        return m == nil ? RespuestaSimulada(204) : RespuestaSimulada(200, ["entity_id": id, "mode": m ?? ""])
    }

    private mutating func apuntar(_ id: String, _ accion: String, _ r: RespuestaSimulada) {
        let como = [200: "ok", 403: "denied", 409: "confirmation_required", 502: "ha_action_failed", 504: "ha_timeout"][r.estado] ?? "invalid"
        hechos.append(Hecho(id: (hechos.last?.id ?? 0) + 1, at: Date(), cosa: id, accion: accion, como: como, motivo: como == "denied" ? "entity_blocked" : nil))
    }

    /// Three days of an invented home, two pages and a bit.
    private static func pasado() -> [Hecho] {
        let base: [(String, String, String, String?, String?, String?)] = [
            ("light.techo_salon", "turn_on", "ok", nil, "MacBook Air de Sito", "Sito"), ("lock.puerta", "unlock", "confirmation_required", nil, "Teléfono de Marta", "Marta"),
            ("lock.puerta", "unlock", "ok", nil, "Teléfono de Marta", "Marta"), ("light.leo", "turn_off", "denied", "entity_blocked", "Pantalla del salón", "Leo"),
            ("cover.salon", "set_cover_position", "ok", nil, "Altavoz de la cocina", nil), ("scene.cine", "turn_on", "ok", nil, "Pantalla del salón", "Marta"),
            ("switch.calefactor", "turn_on", "ha_timeout", nil, "MacBook Air de Sito", "Sito"), ("climate.salon", "set_temperature", "ok", nil, nil, nil),
            ("light.lampara_vieja", "turn_off", "ha_action_failed", nil, "Teléfono de Marta", "Marta"),
        ]
        return (0..<70).map { i in
            let b = base[(69 - i) % base.count]
            return Hecho(id: i + 1, at: Date(timeIntervalSinceNow: -Double(69 - i) * 3700 - 240), cosa: b.0, accion: b.1, como: b.2, motivo: b.3, desde: b.4, quien: b.5)
        }
    }

    private static func no(_ n: UInt16, _ codigo: String, _ motivo: String? = nil) -> RespuestaSimulada {
        var d = ["code": codigo]
        d["reason"] = motivo
        return RespuestaSimulada(n, ["detail": d])
    }

    private mutating func actuar(_ id: String, _ cuerpo: [String: Any]) -> RespuestaSimulada {
        guard let c = cosas.first(where: { $0.id == id }) else { return Self.no(404, "entity_not_found") }
        guard let accion = cuerpo["action"] as? String, Set(cuerpo.keys).isSubset(of: ["action", "params", "confirm"]) else { return Self.no(422, "invalid_params") }
        guard let r = Self.controles(c).first(where: { $0["action"] == accion }) else { return Self.no(422, "unsupported_action") }
        if r["decision"] == "deny" { return Self.no(403, "action_not_allowed", r["reason"]) }
        if r["decision"] == "confirm", cuerpo["confirm"] as? Bool != true { return Self.no(409, "confirmation_required") }
        if id == "light.foco_del_cuadro" { return Self.no(502, "ha_action_failed") }
        if id == "switch.calefactor" { return Self.no(504, "ha_timeout") }
        let p = cuerpo["params"] as? [String: Any] ?? [:]
        if let n = p["position"] as? Int { destinos[id] = n }
        switch accion {
        case "open_cover": destinos[id] = 100
        case "close_cover": destinos[id] = 0
        case "stop_cover": destinos[id] = nil
        default: break
        }
        cambiar(id) { c in Self.aplicar(accion, p, &c) }
        return RespuestaSimulada(200, ["status": "ok"])
    }

    private static func aplicar(_ accion: String, _ p: [String: Any], _ c: inout Cosa) {
        if let v = p["brightness_pct"] as? Int { c.atr["brightness"] = v * 255 / 100 }
        if let v = p["color_temp_kelvin"] as? Int { c.atr["color_temp_kelvin"] = v; c.atr["color_mode"] = "color_temp"; c.atr["rgb_color"] = nil }
        if let v = p["rgb_color"] as? [Int] { c.atr["rgb_color"] = v; c.atr["color_mode"] = "rgb"; c.atr["color_temp_kelvin"] = nil }
        if let v = p["temperature"] as? Double { c.atr["temperature"] = v }
        if let v = p["volume_level"] as? Double { c.atr["volume_level"] = v }
        if let v = p["is_volume_muted"] as? Bool { c.atr["is_volume_muted"] = v }
        if let v = p["percentage"] as? Int { c.atr["percentage"] = v; c.estado = "on" }
        if let v = p["hvac_mode"] as? String { c.estado = v }
        switch (c.dominio, accion) {
        case ("scene", _), ("button", _): c.estado = fecha(Date())
        case ("climate", "turn_on"): c.estado = "heat"
        case ("media_player", "turn_on"): c.estado = "idle"
        case (_, "turn_on"):
            c.estado = "on"
            if c.dominio == "light", c.atr["brightness"] == nil, c.atr["supported_color_modes"] as? [String] != ["onoff"] { c.atr["brightness"] = 140 }
        case (_, "turn_off"): c.estado = "off"
        case (_, "stop_cover"): c.estado = c.atr["current_position"] as? Int == 0 ? "closed" : "open"
        default:
            if let e = ["media_play": "playing", "media_pause": "paused", "media_stop": "idle", "lock": "locked", "unlock": "unlocked", "alarm_disarm": "disarmed",
                        "alarm_arm_home": "armed_home", "alarm_arm_away": "armed_away", "alarm_arm_night": "armed_night", "start": "cleaning", "pause": "paused",
                        "stop": "idle", "return_to_base": "docked", "open_valve": "open", "close_valve": "closed"][accion] { c.estado = e }
        }
        // Like Home Assistant: a light that is off has no brightness and no colour.
        if c.dominio == "light", c.estado == "off" { for k in ["brightness", "color_mode", "color_temp_kelvin", "rgb_color"] { c.atr[k] = nil } }
        if c.dominio == "climate" { c.atr["hvac_action"] = trabaja(c) }
    }

    private static func trabaja(_ c: Cosa) -> String {
        guard let a = c.atr["current_temperature"] as? Double, let o = c.atr["temperature"] as? Double else { return "idle" }
        return c.estado == "off" ? "off" : c.estado == "heat" && a < o ? "heating" : c.estado == "cool" && a > o ? "cooling" : "idle"
    }

    /// What each kind may do, with the delicate ones asking first.
    static func controles(_ c: Cosa) -> [[String: String]] {
        let dia: [String], delicadas: [String]
        switch c.dominio {
        case "light", "switch", "input_boolean": (dia, delicadas) = (["turn_on", "turn_off", "toggle"], [])
        case "fan": (dia, delicadas) = (["turn_on", "turn_off", "toggle", "set_percentage"], [])
        case "cover" where c.clase == "garage": (dia, delicadas) = (["close_cover", "stop_cover"], ["open_cover", "set_cover_position"])
        case "cover": (dia, delicadas) = (["open_cover", "close_cover", "stop_cover", "set_cover_position"], [])
        case "climate": (dia, delicadas) = (["set_temperature", "set_hvac_mode", "turn_on", "turn_off"], [])
        case "media_player":
            (dia, delicadas) = (["media_play", "media_pause", "media_stop", "media_next_track", "media_previous_track", "volume_set", "volume_mute", "turn_on", "turn_off"], [])
        case "scene", "script": (dia, delicadas) = (["turn_on"], [])
        case "button": (dia, delicadas) = (["press"], [])
        case "lock": (dia, delicadas) = (["lock"], ["unlock"])
        case "alarm_control_panel": (dia, delicadas) = (["alarm_arm_home", "alarm_arm_away", "alarm_arm_night"], ["alarm_disarm"])
        case "valve": (dia, delicadas) = (["close_valve"], ["open_valve"])
        case "siren": (dia, delicadas) = (["turn_off"], ["turn_on"])
        case "vacuum": (dia, delicadas) = (["start", "pause", "stop", "return_to_base"], [])
        default: return []
        }
        let conocida = c.politica.map(conocidas.contains) ?? true, veta = !conocida || c.politica == "blocked"
        let pide = c.politica == "all_delicate" || (c.duda && c.politica == nil)
        func fila(_ a: String, _ nivel: String, _ d: String) -> [String: String] {
            var f = ["action": a, "level": pide ? "delicate" : nivel, "decision": veta ? "deny" : pide ? "confirm" : c.politica == "everyday" ? "allow" : d]
            f["reason"] = veta ? "entity_blocked" : nil
            return f
        }
        return dia.map { fila($0, "everyday", "allow") } + delicadas.map { fila($0, "delicate", "confirm") }
    }

    // MARK: The houses

    private static let areas = [("salon", "Salón", "baja"), ("cocina", "Cocina", "baja"), ("entrada", "Entrada", "baja"),
                                ("dormitorio", "Dormitorio", "alta"), ("leo", "Cuarto de Leo", "alta")]

    private static func luz(_ id: String, _ n: String, _ area: String, _ pct: Int, k: Int? = nil, rgb: [Int]? = nil, modos: [String]) -> Cosa {
        var a: [String: any Sendable] = ["supported_color_modes": modos]
        if modos.contains("color_temp") { a["min_color_temp_kelvin"] = 2200; a["max_color_temp_kelvin"] = 6500 }
        if pct > 0 {
            if modos != ["onoff"] { a["brightness"] = pct * 255 / 100 }
            a["color_mode"] = rgb != nil ? "rgb" : k != nil ? "color_temp" : modos[0]
            a["rgb_color"] = rgb
            a["color_temp_kelvin"] = k
        }
        return Cosa(id: "light." + id, nombre: n, area: area, estado: pct > 0 ? "on" : "off", atr: a)
    }

    private static func sensor(_ id: String, _ n: String, _ area: String?, _ clase: String, _ v: String, _ u: String, aparato: String? = nil) -> Cosa {
        Cosa(id: "sensor." + id, nombre: n, clase: clase, area: area, aparato: aparato, estado: v, atr: ["unit_of_measurement": u, "state_class": "measurement"])
    }

    private static func rica() -> [Cosa] {
        let ct = ["color_temp"], todo = ["color_temp", "rgb"]
        func clima(_ id: String, _ n: String, _ a: String, _ e: String, _ hay: Double, _ pide: Double, modos: [String]) -> Cosa {
            var c = Cosa(id: "climate." + id, nombre: n, area: a, estado: e,
                         atr: ["current_temperature": hay, "temperature": pide, "min_temp": 16.0, "max_temp": 28.0, "target_temp_step": 0.5, "hvac_modes": modos])
            c.atr["hvac_action"] = trabaja(c)
            return c
        }
        func binario(_ id: String, _ n: String, _ a: String?, _ clase: String, _ on: Bool) -> Cosa {
            Cosa(id: "binary_sensor." + id, nombre: n, clase: clase, area: a, estado: on ? "on" : "off")
        }
        func cubre(_ id: String, _ n: String, _ a: String, _ p: Int, clase: String = "shutter") -> Cosa {
            Cosa(id: "cover." + id, nombre: n, clase: clase, area: a, estado: p == 0 ? "closed" : "open", atr: ["current_position": p])
        }
        var rota = luz("cabecero", "Cabecero", "dormitorio", 0, modos: ct)
        rota.estado = "unavailable"
        var vetada = luz("leo", "Luz de Leo", "leo", 75, rgb: [92, 190, 255], modos: todo)
        vetada.politica = "blocked"
        var parada = cubre("dormitorio", "Persiana del dormitorio", "dormitorio", 0)
        parada.estado = "unavailable"
        parada.atr = [:]
        return [
            luz("techo_salon", "Luz del techo", "salon", 82, k: 4000, modos: ct), luz("lampara_de_pie", "Lámpara de pie", "salon", 55, k: 2300, modos: ct),
            luz("tira_del_mueble", "Tira del mueble", "salon", 62, rgb: [150, 60, 255], modos: todo),
            luz("lampara_de_mesa", "Lámpara de mesa", "salon", 32, k: 2700, modos: ct), luz("foco_del_cuadro", "Foco del cuadro", "salon", 0, modos: ["brightness"]),
            luz("guirnalda", "Guirnalda", "salon", 0, modos: ["onoff"]),
            clima("salon", "Clima del salón", "salon", "heat", 21.4, 22.5, modos: ["heat", "cool", "off"]), cubre("salon", "Persiana", "salon", 45),
            Cosa(id: "media_player.tele", nombre: "Tele", clase: "tv", area: "salon", estado: "playing", atr: ["volume_level": 0.38, "is_volume_muted": false]),
            Cosa(id: "vacuum.aspiradora", nombre: "Aspiradora", area: "salon", estado: "cleaning"),
            Cosa(id: "switch.arbol", nombre: "Árbol", clase: "outlet", area: "salon", estado: "on"), binario("terraza", "Terraza", "salon", "door", false),
            sensor("temperatura_salon", "Temperatura", "salon", "temperature", "21.4", "°C"), sensor("humedad_salon", "Humedad", "salon", "humidity", "48", "%"),
            sensor("contador", "Contador", "salon", "power", "1840", "W"),
            Cosa(id: "scene.buenos_dias", nombre: "Buenos días", estado: "unknown"), Cosa(id: "scene.cine", nombre: "Cine", estado: "unknown"),
            Cosa(id: "scene.cena", nombre: "Cena", estado: "unknown"), Cosa(id: "scene.buenas_noches", nombre: "Buenas noches", estado: "unknown"),

            luz("plafon_cocina", "Plafón", "cocina", 70, k: 6000, modos: ct), luz("campana", "Campana", "cocina", 0, modos: ["brightness"]),
            luz("despensa", "Despensa", "cocina", 0, modos: ["onoff"]),
            Cosa(id: "switch.cafetera", nombre: "Cafetera", clase: "outlet", area: "cocina", aparato: "cafetera", estado: "off"),
            sensor("cafetera_potencia", "Cafetera potencia", "cocina", "power", "0", "W", aparato: "cafetera"),
            Cosa(id: "sensor.lavadora", nombre: "Lavadora", clase: "enum", area: "cocina", estado: "active"),
            sensor("nevera", "Nevera", "cocina", "temperature", "4", "°C"), binario("ventana_cocina", "Ventana de la cocina", "cocina", "window", true),
            binario("fuga_fregadero", "Fuga del fregadero", "cocina", "moisture", false),
            Cosa(id: "valve.agua", nombre: "Llave del agua", clase: "water", area: "cocina", estado: "open"),

            Cosa(id: "lock.puerta", nombre: "Puerta de casa", area: "entrada", estado: "locked"),
            Cosa(id: "alarm_control_panel.casa", nombre: "Alarma", area: "entrada", estado: "armed_home"),
            Cosa(id: "camera.portal", nombre: "Cámara del portal", area: "entrada", estado: "recording"), binario("pasillo", "Pasillo", "entrada", "motion", true),
            cubre("garaje", "Puerta del garaje", "entrada", 0, clase: "garage"),
            Cosa(id: "person.marta", nombre: "Marta", estado: "home"), Cosa(id: "button.timbre", nombre: "Probar el timbre", area: "entrada", estado: "unknown"),

            luz("mesilla_marta", "Lámpara de la mesilla de Marta", "dormitorio", 18, k: 2300, modos: ct), rota,
            clima("dormitorio", "Aire del dormitorio", "dormitorio", "cool", 25, 23, modos: ["cool", "off"]), parada,
            Cosa(id: "fan.dormitorio", nombre: "Ventilador", area: "dormitorio", estado: "on", atr: ["percentage": 40]),
            sensor("co2", "CO₂ del dormitorio", "dormitorio", "carbon_dioxide", "640", "ppm"),

            vetada, cubre("leo", "Persiana de Leo", "leo", 100),
            Cosa(id: "media_player.leo", nombre: "Altavoz de Leo", clase: "speaker", area: "leo", estado: "paused", atr: ["volume_level": 0.2]),
            Cosa(id: "switch.calefactor", nombre: "Calefactor", clase: "outlet", area: "leo", estado: "off"),
            Cosa(id: "switch.rele_2", nombre: "Relé 2", area: "entrada", estado: "off", duda: true),
            Cosa(id: "switch.canal_b", nombre: "Interruptor del cuadro, canal B", area: "cocina", estado: "on", duda: true),
            Cosa(id: "script.riego", nombre: "Regar la terraza", area: "salon", estado: "off", duda: true),
            sensor("pila_leo", "Pila del sensor de Leo", "leo", "battery", "71", "%"),
        ]
    }

    /// 800 entities, to measure with.
    private static func enorme() -> [Cosa] {
        rica() + (0..<760).map { i in
            let a = areas[i % 5].0
            switch i % 8 {
            case 0: return luz("extra_\(i)", "Lámpara \(i)", a, i % 3 * 40, k: 2200 + i * 5, modos: ["color_temp"])
            case 1: return Cosa(id: "switch.extra_\(i)", nombre: "Enchufe \(i)", clase: "outlet", area: a, estado: i % 2 == 0 ? "on" : "off")
            case 2: return sensor("temp_\(i)", "Temperatura \(i)", a, "temperature", String(15 + i % 12), "°C")
            case 3: return sensor("hum_\(i)", "Humedad \(i)", a, "humidity", String(30 + i % 50), "%")
            case 4: return Cosa(id: "binary_sensor.extra_\(i)", nombre: "Ventana \(i)", clase: "window", area: a, estado: "off")
            case 5: return sensor("w_\(i)", "Consumo \(i)", a, "power", String(i), "W")
            case 6: return Cosa(id: "cover.extra_\(i)", nombre: "Persiana \(i)", clase: "shutter", area: a, estado: "open", atr: ["current_position": 1 + i % 99])
            default: return Cosa(id: "sensor.diag_\(i)", nombre: "Diagnóstico \(i)", area: a, estado: "ok", categoria: "diagnostic")
            }
        }
    }
}
