import Foundation

/// The house as the gateway sends it (`/home/ha/stream`, `/home/ha/controls`). Tolerant: only the
/// entity's id is needed; a field with an odd shape counts as missing, never as a broken house.
nonisolated struct Entidad: Decodable, Equatable, Sendable {
    let id: String
    var nombre: String
    var clase: String?
    var area: String?
    var dispositivo: String?
    /// `nil`: Home Assistant gives it no state.
    var estado: String?
    var cambio: String?
    var atr = Atributos()
    var oculta = false
    var categoria: String?

    var dominio: String { String(id.prefix { $0 != "." }) }
    var responde: Bool { estado != "unavailable" }
    /// A state to show; `unknown` is normal in a button nobody has pressed.
    var conDato: Bool { estado != nil && estado != "unknown" && responde }
    var numero: Double? { estado.flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil } }

    private enum Clave: String, CodingKey {
        case entity_id, name, device_class, area_id, device_id, state, last_changed, attributes, hidden, entity_category
    }

    init(id: String, nombre: String? = nil, clase: String? = nil, area: String? = nil, dispositivo: String? = nil,
         estado: String? = nil, atr: Atributos = .init(), categoria: String? = nil) {
        self.id = id
        self.nombre = nombre ?? id
        self.clase = clase
        self.area = area
        self.dispositivo = dispositivo
        self.estado = estado
        self.atr = atr
        self.categoria = categoria
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Clave.self)
        id = try c.decode(String.self, forKey: .entity_id)
        nombre = c.si(.name) ?? id
        clase = c.si(.device_class)
        area = c.si(.area_id)
        dispositivo = c.si(.device_id)
        estado = c.si(.state)
        cambio = c.si(.last_changed)
        atr = c.si(.attributes) ?? .init()
        oculta = c.si(.hidden) ?? false
        categoria = c.si(.entity_category)
    }
}

nonisolated struct Atributos: Decodable, Equatable, Sendable {
    var unidad: String?
    var icono: String?
    var brillo: Double?
    var modoColor: String?
    var modosColor: [String] = []
    var kelvin: Double?
    var kelvinMin: Double?
    var kelvinMax: Double?
    var rgb: [Double]?
    var temperatura: Double?
    var temperaturaAhora: Double?
    var temperaturaMin: Double?
    var temperaturaMax: Double?
    var paso: Double?
    var modosClima: [String] = []
    var haciendo: String?
    var posicion: Double?
    var porcentaje: Double?
    var volumen: Double?
    var mudo: Bool?

    private enum Clave: String, CodingKey {
        case unit_of_measurement, icon, brightness, color_mode, supported_color_modes, color_temp_kelvin
        case min_color_temp_kelvin, max_color_temp_kelvin, rgb_color, temperature, current_temperature
        case min_temp, max_temp, target_temp_step, hvac_modes, hvac_action, current_position, percentage
        case volume_level, is_volume_muted
    }

    init() {}

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Clave.self)
        unidad = c.si(.unit_of_measurement)
        icono = c.si(.icon)
        brillo = c.si(.brightness)
        modoColor = c.si(.color_mode)
        modosColor = c.si(.supported_color_modes) ?? []
        kelvin = c.si(.color_temp_kelvin)
        kelvinMin = c.si(.min_color_temp_kelvin)
        kelvinMax = c.si(.max_color_temp_kelvin)
        rgb = c.si(.rgb_color)
        if rgb?.count != 3 { rgb = nil }
        temperatura = c.si(.temperature)
        temperaturaAhora = c.si(.current_temperature)
        temperaturaMin = c.si(.min_temp)
        temperaturaMax = c.si(.max_temp)
        paso = c.si(.target_temp_step)
        modosClima = c.si(.hvac_modes) ?? []
        haciendo = c.si(.hvac_action)
        posicion = c.si(.current_position)
        porcentaje = c.si(.percentage)
        volumen = c.si(.volume_level)
        mudo = c.si(.is_volume_muted)
    }
}

nonisolated extension KeyedDecodingContainer {
    /// The value if it is there with the shape expected; `nil` otherwise.
    func si<T: Decodable>(_ k: Key) -> T? { (try? decodeIfPresent(T.self, forKey: k)) ?? nil }
}

/// One element of a list: a bad one is skipped, not the whole list.
nonisolated struct Suelto<T: Decodable>: Decodable {
    let valor: T?
    init(from d: Decoder) throws { valor = try? T(from: d) }
}
extension Suelto: Equatable where T: Equatable {}
extension Suelto: Sendable where T: Sendable {}

nonisolated struct Planta: Decodable, Equatable, Sendable { let floor_id: String; let level: Double? }
nonisolated struct Area: Decodable, Equatable, Sendable { let area_id: String; let name: String; let floor_id: String? }

/// The whole house. When it was taken (`as_of`) is left out on purpose: it is new every 25 s and
/// would make two equal photos different.
nonisolated struct FotoCasa: Equatable, Sendable {
    var plantas: [Planta] = []
    var areas: [Area] = []
    var entidades: [Entidad] = []
}

nonisolated enum SucesoCasa: Equatable, Sendable {
    /// `ready`, `syncing`, `disconnected`, `unavailable`, `auth_invalid`, `disabled` (may grow).
    case estado(String)
    case foto(FotoCasa)
    case cambio(id: String, estado: String?, cuando: String?, atr: Atributos)
    case quitada(String)

    private enum Clave: String, CodingKey {
        case type, status, floors, areas, entities, entity_id, state, last_changed, attributes, removed
    }

    /// `nil`: an event this app does not know.
    static func leer(_ datos: Data) -> SucesoCasa? { (try? JSONDecoder().decode(Sobre.self, from: datos))?.suceso }

    private struct Sobre: Decodable {
        let suceso: SucesoCasa?
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: Clave.self)
            switch try c.decode(String.self, forKey: .type) {
            case "status": suceso = .estado(try c.decode(String.self, forKey: .status))
            case "snapshot":
                func lista<T: Decodable>(_ k: Clave) -> [T] { (c.si(k) as [Suelto<T>]?)?.compactMap(\.valor) ?? [] }
                suceso = .foto(FotoCasa(plantas: lista(.floors), areas: lista(.areas), entidades: lista(.entities)))
            case "state":
                let id = try c.decode(String.self, forKey: .entity_id)
                suceso = c.si(.removed) == true ? .quitada(id)
                    : .cambio(id: id, estado: c.si(.state), cuando: c.si(.last_changed), atr: c.si(.attributes) ?? .init())
            default: suceso = nil
            }
        }
    }
}

/// Server-sent events from text cut anywhere. Works on bytes: `\r\n` is one `Character` in Swift, and
/// a cut between both would hide the end of the line.
nonisolated struct LectorSSE {
    private var linea: [UInt8] = []
    private var datos: [UInt8] = []
    private var hayDatos = false
    private var trasCR = false
    /// The wait the server asks for before opening again, in ms.
    private(set) var reintento: Int?

    /// The data of each event that ends in this piece.
    mutating func leer(_ trozo: String) -> [Data] {
        var salen: [Data] = []
        for b in trozo.utf8 {
            if b == 0x0A, trasCR { trasCR = false; continue }
            trasCR = b == 0x0D
            guard b == 0x0A || b == 0x0D else { linea.append(b); continue }
            if let d = acabaLinea() { salen.append(d) }
        }
        return salen
    }

    private mutating func acabaLinea() -> Data? {
        defer { linea.removeAll(keepingCapacity: true) }
        if linea.isEmpty {
            defer { datos.removeAll(keepingCapacity: false); hayDatos = false }
            return hayDatos ? Data(datos) : nil
        }
        let corte = linea.firstIndex(of: 0x3A) ?? linea.endIndex
        var valor = linea[min(corte + 1, linea.endIndex)...]
        if valor.first == 0x20 { valor = valor.dropFirst() }
        switch String(decoding: linea[..<corte], as: UTF8.self) {
        case "data":
            if hayDatos { datos.append(0x0A) }
            datos.append(contentsOf: valor)
            hayDatos = true
        case "retry": reintento = Int(String(decoding: valor, as: UTF8.self)) ?? reintento
        default: break // a comment (`: ping`), or a field not used here
        }
        return nil
    }

    /// The house's events, read and decoded away from the main thread: a photo may pass 1 MB.
    static func sucesos(_ flujo: AsyncThrowingStream<String, Error>) -> AsyncThrowingStream<SucesoCasa, Error> {
        AsyncThrowingStream { salida in
            let t = Task.detached(priority: .userInitiated) {
                var lector = LectorSSE()
                do {
                    for try await trozo in flujo {
                        for d in lector.leer(trozo) { if let s = SucesoCasa.leer(d) { salida.yield(s) } }
                    }
                    salida.finish()
                } catch { salida.finish(throwing: error) }
            }
            salida.onTermination = { _ in t.cancel() }
        }
    }
}

// MARK: What may be done (`house_controls`)

nonisolated struct ControlCasa: Decodable, Equatable, Sendable {
    enum Decision: String, Decodable, Sendable { case allow, confirm, deny }
    let action: String
    let decision: Decision
    let reason: String?

    init(_ action: String, _ decision: Decision = .allow, reason: String? = nil) {
        self.action = action
        self.decision = decision
        self.reason = reason
    }

    private enum Clave: String, CodingKey { case action, decision, reason }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Clave.self)
        action = try c.decode(String.self, forKey: .action)
        decision = c.si(.decision) ?? .deny // a decision this app does not know never opens anything
        reason = c.si(.reason)
    }

    /// Why not, in plain words.
    static func motivo(_ r: String?) -> String {
        switch r {
        case "not_exposed": "Home Assistant no lo comparte con Fogar."
        case "delicate_requires_admin": "Solo puede hacerlo quien tiene permiso para abrir puertas."
        case "entity_blocked": "En Fogar está marcado para que no se toque."
        case "missing_scope": "Tu cuenta puede verlo, pero no manejarlo."
        default: "Fogar no ha podido comprobar si puedes, así que no se toca."
        }
    }
}

nonisolated struct ControlesCasa: Decodable, Sendable {
    let porEntidad: [String: [ControlCasa]]
    private enum Clave: String, CodingKey { case entities }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Clave.self)
        porEntidad = try c.decode([String: [Suelto<ControlCasa>]].self, forKey: .entities).mapValues { $0.compactMap(\.valor) }
    }
}
