import FogarWire
import Foundation
import Observation

// Running the house, beside handling it: what each device lets one do from Fogar, what was done and
// by whom, and speaking through a device.

/// «Desde Fogar»: what the gateway keeps for one device; without it, its catalog decides.
nonisolated enum ModoCasa: String, CaseIterable, Identifiable, Sendable {
    case catalogo = "", cotidiano = "everyday", delicado = "all_delicate", intocable = "blocked"
    var id: String { rawValue }

    var titulo: String {
        switch self {
        case .catalogo: "Según el catálogo"
        case .cotidiano: "Cotidiano"
        case .delicado: "Todo delicado"
        case .intocable: "No se toca"
        }
    }
    var explica: String {
        switch self {
        case .catalogo: "Lo de cada día, quien pueda controlar la casa. Lo delicado, quien pueda abrir puertas y confirmando."
        case .cotidiano: "Quien pueda controlar la casa lo usa sin confirmar, también los asistentes."
        case .delicado: "Solo lo usa quien tiene permiso para abrir puertas, y siempre confirmando."
        case .intocable: "Nadie lo cambia desde Fogar, tampoco tú. Se sigue viendo."
        }
    }
}

nonisolated struct PoliticasCasa: Decodable, Equatable, Sendable {
    /// What is kept, whether it counts today or not. A mode this app or the gateway does not know
    /// counts as «No se toca», as the gateway does.
    private(set) var guardadas: [String: ModoCasa] = [:]
    private(set) var raras: Set<String> = []
    private(set) var clasificables: Set<String> = []
    private(set) var sinClasificar: Set<String> = []

    private enum Clave: String, CodingKey { case policies, classifiable, unclassified }
    private struct Una: Decodable { let entity_id: String; let mode: String?; let known: Bool? }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Clave.self)
        for p in try c.decode([Suelto<Una>].self, forKey: .policies).compactMap(\.valor) {
            let m = p.known == false ? nil : p.mode.flatMap(ModoCasa.init).flatMap { $0 == .catalogo ? nil : $0 }
            guardadas[p.entity_id] = m ?? .intocable
            if m == nil { raras.insert(p.entity_id) }
        }
        clasificables = Set(c.si(.classifiable) as [String]? ?? [])
        sinClasificar = Set(c.si(.unclassified) as [String]? ?? [])
    }

    /// The gateway has taken `m` for it.
    mutating func acepta(_ id: String, _ m: ModoCasa) {
        guardadas[id] = m == .catalogo ? nil : m
        raras.remove(id)
        if m != .catalogo { sinClasificar.remove(id) }
    }

    /// What counts now: a «Cotidiano» that no longer holds (given to another device, or a garage
    /// today) does not.
    func modo(_ id: String) -> ModoCasa {
        guard let m = guardadas[id] else { return .catalogo }
        return m == .cotidiano && !(clasificables.contains(id) && !sinClasificar.contains(id)) ? .catalogo : m
    }
    func opciones(_ id: String) -> [ModoCasa] { ModoCasa.allCases.filter { $0 != .cotidiano || clasificables.contains(id) } }
    func explica(_ id: String) -> String {
        if raras.contains(id) { return "Fogar no reconoce el ajuste guardado: cuenta como «No se toca»." }
        let m = modo(id)
        return m == .catalogo && sinClasificar.contains(id) ? "Sin clasificar: Fogar no sabe qué hace. Hasta que lo marques, solo lo usa quien tiene permiso para abrir puertas, y confirmando." : m.explica
    }
}

/// One order given to the house from Fogar.
nonisolated struct HechoCasa: Decodable, Equatable, Identifiable, Sendable {
    struct Quien: Decodable, Equatable, Sendable { let name: String? }
    let id: Int
    let at: String?
    let entity_id: String
    let action: String
    let outcome: String
    let reason: String?
    /// `machine` or `device`.
    let actor: String?
    /// nil with `device`: it is gone.
    let device: Quien?
    let user: Quien?

    private var dominio: String { String(entity_id.prefix { $0 != "." }) }

    /// «Abrir», «Encender»… An action this app does not know is a plain change.
    var verbo: String {
        switch ("\(dominio).\(action)", action) {
        case ("scene.turn_on", _): "Poner"
        case ("script.turn_on", _): "Ejecutar"
        case (_, "turn_on"): "Encender"
        case (_, "turn_off"): "Apagar"
        case (_, "toggle"): "Encender o apagar"
        case (_, "set_percentage"): "Cambiar la velocidad"
        case (_, "open_cover"), (_, "unlock"), (_, "open"), (_, "open_valve"): "Abrir"
        case (_, "close_cover"), (_, "lock"), (_, "close_valve"): "Cerrar"
        case (_, "stop_cover"), (_, "media_stop"), (_, "stop"): "Parar"
        case (_, "set_cover_position"), (_, "set_valve_position"): "Mover"
        case (_, "set_temperature"): "Cambiar la temperatura"
        case (_, "set_hvac_mode"): "Cambiar el modo"
        case (_, "media_play"): "Reproducir"
        case (_, "media_pause"), (_, "pause"): "Pausar"
        case (_, "media_next_track"): "Pasar a la siguiente"
        case (_, "media_previous_track"): "Volver a la anterior"
        case (_, "volume_set"): "Cambiar el volumen"
        case (_, "volume_mute"): "Silenciar"
        case (_, "press"): "Pulsar"
        case (_, "alarm_arm_home"): "Armar en casa"
        case (_, "alarm_arm_away"): "Armar fuera"
        case (_, "alarm_arm_night"): "Armar de noche"
        case (_, "alarm_disarm"): "Desarmar"
        case (_, "start"): "Empezar"
        case (_, "return_to_base"): "Volver a la base"
        default: "Cambiar"
        }
    }

    /// «Marta, desde Tele del salón».
    var quien: String {
        let donde = actor == "machine" ? "el propio Fogar" : device?.name ?? "un dispositivo que ya no está"
        return user?.name.map { "\($0), desde \(donde)" } ?? (actor == "machine" ? "El propio Fogar" : "Desde \(donde)")
    }

    var resultado: String {
        switch outcome {
        case "ok": "Hecho"
        case "denied": "No permitido"
        case "confirmation_required": "Sin confirmar"
        case "ha_timeout": "Sin respuesta a tiempo"
        case "ha_action_failed": "Home Assistant la rechazó"
        case "ha_unavailable": "Home Assistant sin conexión"
        case "invalid": "No válida"
        default: "No salió bien"
        }
    }
    /// Being told no, or never saying yes, is the house working as it should.
    var esFallo: Bool { !["ok", "denied", "confirmation_required"].contains(outcome) }
    var porque: String? { outcome == "denied" ? ControlCasa.motivo(reason) : nil }
}

nonisolated struct HojaHechos: Decodable, Sendable {
    let filas: [HechoCasa]
    /// Of all that came, also what this app could not read: what decides if there is more, and from where.
    let vinieron: Int
    let ultima: Int?

    private enum Clave: String, CodingKey { case actions }
    private struct Solo: Decodable { let id: Int }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Clave.self)
        filas = try c.decode([Suelto<HechoCasa>].self, forKey: .actions).compactMap(\.valor)
        let ids = try c.decode([Suelto<Solo>].self, forKey: .actions)
        vinieron = ids.count
        ultima = ids.compactMap(\.valor?.id).min()
    }
}

/// «Actividad de la casa»: the newest first, a page at a time.
@Observable final class ActividadCasa {
    static let pagina = 30
    private(set) var filas: [HechoCasa]?
    private(set) var hayMas = false
    private(set) var leyendo = false
    private(set) var fallo: String?
    @ObservationIgnored private var ultima: Int?
    @ObservationIgnored private var fallaronMas = false
    @ObservationIgnored private let puerta: any PuertaCasa

    init(_ p: any PuertaCasa) { puerta = p }

    /// The first page. Again, only what is new goes before what is already there; if a whole page is
    /// new, there may be a gap, and it starts over.
    func leer() async { await pide(nil, llega) }

    /// The first page, and again after each notice while the page is up. Those say nothing: neither
    /// the button waits nor a failure shows over what is already there.
    func seguir(_ avisos: AsyncStream<Void>, espera: Duration = .seconds(2)) async {
        await leer()
        for await _ in avisos {
            // The gateway notes an order once it ends, and several come together.
            try? await Task.sleep(for: espera)
            guard !Task.isCancelled else { return }
            guard let h = try? await puerta.hechosCasa(antes: nil) else { continue }
            llega(h)
            if fallo != nil, !fallaronMas { fallo = nil }
        }
    }

    private func llega(_ h: HojaHechos) {
        if let filas, let nueva = filas.first?.id, h.filas.last.map({ $0.id <= nueva }) ?? true {
            let nuevas = h.filas.filter { $0.id > nueva }
            if !nuevas.isEmpty { self.filas = nuevas + filas }
        } else {
            if filas != h.filas { filas = h.filas }
            ultima = h.ultima
            hayMas = h.vinieron >= Self.pagina
        }
    }

    func leerMas() async {
        guard let ultima else { return }
        await pide(ultima) { h in
            guard self.ultima == ultima else { return } // it started over meanwhile
            filas = (filas ?? []) + h.filas.filter { $0.id < ultima }
            hayMas = h.vinieron >= Self.pagina && h.ultima != nil
            self.ultima = h.ultima ?? ultima
        }
    }

    func reintentar() async { if fallaronMas { await leerMas() } else { await leer() } }

    private func pide(_ antes: Int?, _ llega: (HojaHechos) -> Void) async {
        guard !leyendo else { return }
        leyendo = true
        defer { leyendo = false }
        do throws(FalloPasarela) {
            llega(try await puerta.hechosCasa(antes: antes))
            if fallo != nil { fallo = nil }
        } catch { (fallo, fallaronMas) = (error.texto, antes != nil) }
    }

    /// Together by day, as they are told.
    static func porDias(_ l: [HechoCasa], ahora: Date = Date(), calendario: Calendar = .current) -> [(dia: String, filas: [HechoCasa])] {
        l.reduce(into: []) { s, h in
            let d = Textos.fechaGateway(h.at).map { TextosCasa.dia($0, ahora: ahora, calendario: calendario) } ?? "Sin fecha"
            if s.last?.dia == d { s[s.count - 1].filas.append(h) } else { s.append((d, [h])) }
        }
    }
}

/// «Decir algo»: what is written sounds as it is, without the agent.
@Observable final class VozCasa {
    static let maximo = 1000
    enum Paso: Equatable { case nada, enviando, enviado(String), fallo(String) }

    private(set) var altavoces: [AparatoHogar]?
    private(set) var noCarga: String?
    var destino: String?
    var texto = "" { didSet { if texto != oldValue, paso != .enviando, !texto.isEmpty { paso = .nada } } }
    private(set) var paso = Paso.nada
    @ObservationIgnored private let puerta: any PuertaCasa

    init(_ p: any PuertaCasa) { puerta = p }

    private var limpio: String { texto.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Counted as the gateway does, not as a person sees them.
    var largo: String? { limpio.unicodeScalars.count > Self.maximo ? "Como mucho \(Self.maximo) caracteres." : nil }
    var puede: Bool { paso != .enviando && destino != nil && !limpio.isEmpty && largo == nil }

    /// The home's own, active, that sound and have their notices on.
    nonisolated static func sirve(_ a: AparatoHogar) -> Bool {
        let suena = a.output_mode.flatMap { $0.isEmpty ? nil : $0.contains("audio") } ?? (a.client_type != "web")
        return a.user_id == nil && a.client_type != "ha" && a.is_active && a.push_enabled != false && suena
    }

    func cargar() async {
        do throws(FalloPasarela) {
            let l = try await puerta.aparatosHogar().filter(Self.sirve)
            // Only the first time: the chosen one gone, another room is never chosen for them.
            if altavoces == nil { destino = (l.first { $0.connected == true } ?? l.first)?.id }
            else if !l.contains(where: { $0.id == destino }) { destino = nil }
            (altavoces, noCarga) = (l, nil)
        } catch { if altavoces == nil { noCarga = error.texto } }
    }

    func decir() async {
        guard puede, let destino else { return }
        let dicho = texto
        paso = .enviando
        do throws(FalloPasarela) {
            try await puerta.decirCasa(destino, limpio)
            if texto == dicho { texto = "" }
            // Taken into its queue: nobody says when it sounds.
            paso = .enviado("En cola en \(altavoces?.first { $0.id == destino }?.name ?? "el altavoz").")
        } catch {
            paso = .fallo(Self.motivo(error))
            await cargar()
        }
    }

    static let sesionVieja = "Esta sesión es de antes de que se pudiera hablar por los altavoces. Cierra sesión y vuelve a entrar una vez."

    static func motivo(_ f: FalloPasarela) -> String {
        switch f {
        case .rechazado(_, "device_offline"): "Está apagado o sin conexión."
        case .rechazado(_, "device_no_audio"): "Está conectado, pero ahora no puede sonar."
        case .rechazado(_, "push_disabled"): "Tiene los avisos apagados."
        case .rechazado(_, "device_not_found"): "Ese aparato ya no está en la casa."
        case .rechazado(_, "tts_unavailable"): "La voz de Fogar no funciona ahora mismo."
        case .rechazado(_, "busy"): "Aún tiene avisos por decir. Espera un poco."
        case .rechazado(_, "device_not_allowed"): "Es el dispositivo de una persona: solo suenan los de la casa."
        case .rechazado(_, "missing_scope"): sesionVieja
        case _ where f.incierta: "Fogar no ha contestado: puede que suene. Espera antes de repetirlo."
        default: f.texto
        }
    }
}

extension TextosCasa {
    /// «Hoy», «Ayer», «24 de diciembre».
    static func dia(_ d: Date, ahora: Date, calendario c: Calendar) -> String {
        if c.isDate(d, inSameDayAs: ahora) { return "Hoy" }
        if let ayer = c.date(byAdding: .day, value: -1, to: ahora), c.isDate(d, inSameDayAs: ayer) { return "Ayer" }
        let f = Date.FormatStyle(locale: Locale(identifier: "es_ES"), calendar: c, timeZone: c.timeZone).day().month(.wide)
        return d.formatted(c.isDate(d, equalTo: ahora, toGranularity: .year) ? f : f.year())
    }
    static func hora(_ d: Date) -> String { d.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute().locale(Locale(identifier: "es_ES"))) }

    /// What is left to call something that is no longer in the house: «Lampara vieja».
    static func nombreDeId(_ id: String) -> String {
        let n = (id.split(separator: ".", maxSplits: 1).last.map(String.init) ?? id).replacingOccurrences(of: "_", with: " ")
        return n.prefix(1).uppercased() + n.dropFirst()
    }
}
