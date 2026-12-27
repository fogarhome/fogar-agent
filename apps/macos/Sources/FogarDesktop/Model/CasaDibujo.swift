import Foundation

/// How an entity is drawn and handled. Fogar works it out from its kind, its class and its name;
/// what it does not know gets the plain box.
nonisolated enum Dibujo: Equatable, Sendable {
    enum Lampara: Sendable { case colgante, pie, mesa, tira, foco, bombilla, plafon, guirnalda }
    enum Medida_: Sendable { case co2, particulas, ruido, claridad }
    enum Caja: Sendable { case valvula, sirena, boton, guion, otro }

    case luz(Lampara)
    case clima, persiana, tele, altavoz, robot, ventilador
    case cerradura, alarma, puerta, camara
    case enchufe, interruptor
    case termometro, humedad, contador, medida(Medida_), movimiento, fuga, pila, persona
    case lavadora, nevera
    case caja(Caja)

    static func de(_ e: Entidad) -> Dibujo {
        let n = plano(e.nombre)
        func dice(_ claves: String...) -> Bool { claves.contains { n.contains($0) } }
        let palabras = Set(n.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        func palabra(_ claves: String...) -> Bool { claves.contains(where: palabras.contains) }
        switch e.dominio {
        case "light":
            if dice("guirnalda", "navidad", "farolillo", "string light") { return .luz(.guirnalda) }
            if palabra("tira", "tiras", "led", "leds", "strip") || dice("cabecero", "estanteria", "mueble", "zocalo") { return .luz(.tira) }
            if dice("mesilla", "mesita", "escritorio", "flexo", "desk", "bedside") || palabra("mesa") { return .luz(.mesa) }
            if palabra("pie", "floor") { return .luz(.pie) }
            if dice("foco", "campana", "downlight", "aplique") || palabra("spot", "spots") { return .luz(.foco) }
            if dice("plafon") { return .luz(.plafon) }
            if dice("techo", "colgante", "ceiling", "pendant", "comedor") || palabra("arana") { return .luz(.colgante) }
            if dice("lampara", "lamp") { return .luz(.mesa) }
            return .luz(.bombilla)
        case "climate": return .clima
        case "cover": return .persiana
        case "media_player":
            return e.clase == "tv" || (e.clase == nil && (dice("tele", "chromecast") || palabra("tv"))) ? .tele : .altavoz
        case "vacuum": return .robot
        case "fan": return .ventilador
        case "lock": return .cerradura
        case "alarm_control_panel": return .alarma
        case "camera": return .camara
        case "switch": return e.clase == "switch" || dice("interruptor", "luz ") ? .interruptor : .enchufe
        case "input_boolean": return .interruptor
        case "person", "device_tracker": return .persona
        case "valve": return .caja(.valvula)
        case "siren": return .caja(.sirena)
        case "button", "input_button": return .caja(.boton)
        case "script": return .caja(.guion)
        case "binary_sensor":
            switch e.clase {
            case "door", "window", "opening", "garage_door": return .puerta
            case "motion", "occupancy", "moving", "vibration": return .movimiento
            case "presence": return .persona
            case "moisture", "smoke", "gas", "carbon_monoxide": return .fuga
            case "battery": return .pila
            default: return dice("lavadora", "secadora", "lavavajillas") ? .lavadora : .caja(.otro)
            }
        case "sensor":
            switch e.clase {
            case "temperature": return dice("nevera", "frigo", "congelador") ? .nevera : .termometro
            case "humidity", "moisture": return .humedad
            case "power", "energy", "current", "voltage", "apparent_power": return .contador
            case "battery": return .pila
            case "carbon_dioxide", "carbon_monoxide", "volatile_organic_compounds", "aqi": return .medida(.co2)
            case "pm1", "pm25", "pm10": return .medida(.particulas)
            case "sound_pressure", "signal_strength": return .medida(.ruido)
            case "illuminance": return .medida(.claridad)
            default: return dice("lavadora", "secadora", "lavavajillas") && e.numero == nil ? .lavadora : .caja(.otro)
            }
        default: return .caja(.otro)
        }
    }

    /// Not the temperature of a room.
    static func fueraDeCasa(_ e: Entidad) -> Bool {
        let n = plano(e.nombre)
        return ["exterior", "fuera", "terraza", "patio", "jardin", "agua", "horno", "piscina", "garaje", "caldera", "procesador", "cpu"].contains { n.contains($0) }
    }

    /// Lower case, no accents.
    static func plano(_ t: String) -> String { t.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "es_ES")) }

    /// Worth seeing every day. The rest is in Todos los aparatos.
    func enInicio(_ e: Entidad) -> Bool {
        switch self {
        case .contador: e.clase == "power" // a plug also counts volts, amps and kWh
        case .persona: e.dominio != "device_tracker" // the phones of who already has a person
        case .pila, .caja(.boton), .caja(.guion), .caja(.otro), .medida: false
        default: true
        }
    }

    /// Only read, never touched: thinner line.
    var soloLee: Bool {
        switch self {
        case .puerta, .camara, .termometro, .humedad, .contador, .medida, .movimiento, .fuga, .pila, .persona, .lavadora, .nevera: true
        default: false
        }
    }

    enum Familia: Int, CaseIterable, Identifiable {
        case luces, clima, sonido, aire, seguridad, camaras, enchufes, personas, aberturas, electro, energia, ambiente, sensores, pilas, otros, ajustes
        var id: Int { rawValue }
        var titulo: String {
            switch self {
            case .luces: "Luces"
            case .clima: "Clima y persianas"
            case .sonido: "Tele y sonido"
            case .aire: "Aire y limpieza"
            case .seguridad: "Cerraduras y alarma"
            case .camaras: "Cámaras"
            case .enchufes: "Enchufes e interruptores"
            case .personas: "Personas"
            case .aberturas: "Puertas y ventanas"
            case .electro: "Electrodomésticos"
            case .energia: "Energía"
            case .ambiente: "Ambiente"
            case .sensores: "Sensores"
            case .pilas: "Pilas"
            case .otros: "Otros aparatos"
            case .ajustes: "Ajustes y diagnóstico"
            }
        }
    }

    var familia: Familia {
        switch self {
        case .luz: .luces
        case .clima, .persiana: .clima
        case .tele, .altavoz: .sonido
        case .robot, .ventilador: .aire
        case .cerradura, .alarma: .seguridad
        case .camara: .camaras
        case .enchufe, .interruptor: .enchufes
        case .persona: .personas
        case .puerta: .aberturas
        case .lavadora, .nevera: .electro
        case .contador: .energia
        case .termometro, .humedad, .medida: .ambiente
        case .movimiento, .fuga: .sensores
        case .pila: .pilas
        case .caja: .otros
        }
    }

    /// Its place in a room: lights, what is handled, what is read.
    var orden: Int {
        switch self {
        case .luz(.colgante), .luz(.plafon): -3
        case .luz(.pie): -2
        case .luz(.mesa), .luz(.tira): -1
        case .luz: 1
        case .clima: 2
        case .persiana: 3
        case .tele: 4
        case .altavoz: 5
        case .robot: 6
        case .ventilador: 7
        case .cerradura: 8
        case .alarma: 9
        case .enchufe: 10
        case .interruptor: 11
        case .puerta: 12
        case .termometro: 13
        case .humedad: 14
        case .contador: 15
        case .lavadora: 16
        case .nevera: 17
        case .persona: 18
        case .movimiento: 19
        case .fuga: 20
        case .camara: 21
        case .medida: 22
        case .caja: 23
        case .pila: 24
        }
    }
}
