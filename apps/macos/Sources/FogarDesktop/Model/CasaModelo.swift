import FogarWire
import Foundation
import Observation

/// One entity on screen: what the house says and, over it, what the person has just asked for.
@Observable
final class Aparato: Identifiable {
    enum Aviso: Equatable {
        /// Sent more than 3 s ago.
        case tarda
        /// It did not happen, and why.
        case fallo(String)
        /// Nobody answered in time: it may have happened.
        case duda
    }
    /// How an order ended; `sustituida`: a newer one took its place before it left.
    enum Fin { case hecha, fallo, duda, sustituida }

    nonisolated let id: String
    nonisolated let esLuz: Bool
    fileprivate(set) var real: Entidad
    /// Apart from `real`: what lays out a page reads these, and is not laid out again at every reading.
    private(set) var nombre: String
    /// A setting, a diagnostic or a hidden one.
    private(set) var menor: Bool
    /// While a finger drags or an order is on its way: never moved by the stream.
    fileprivate(set) var pedido: Entidad?
    fileprivate(set) var aviso: Aviso?
    /// `nil`: not known yet, so it is not offered.
    fileprivate(set) var controles: [ControlCasa]?
    /// An order that waits for the person's «yes».
    var pregunta: Orden?
    /// The drawing and the family come from its kind, class and name.
    private(set) var dibujo: Dibujo
    /// The power sensor of the same device, shown inside a plug's card.
    fileprivate(set) var consumo: Aparato?

    @ObservationIgnored fileprivate var arrastra = false
    /// What was asked before the drag, to go back to if it is cancelled.
    @ObservationIgnored fileprivate var previo: Entidad?
    @ObservationIgnored fileprivate var enviando = false
    @ObservationIgnored fileprivate var cola: [(orden: Orden, confirmada: Bool, fin: (Fin) -> Void)] = []
    @ObservationIgnored fileprivate var ultima: Orden?
    @ObservationIgnored fileprivate var espera: Task<Void, Never>?

    init(_ e: Entidad) {
        id = e.id
        esLuz = e.esLuz
        real = e
        nombre = e.nombre
        menor = e.categoria != nil || e.oculta
        dibujo = Dibujo.de(e)
    }

    /// What the card shows.
    var e: Entidad { pedido ?? real }
    var puedeRepetir: Bool { ultima != nil && real.dominio != "lock" && real.dominio != "alarm_control_panel" }

    func control(_ accion: String) -> ControlCasa? { controles?.first { $0.action == accion } }
    /// Allowed, maybe after a question.
    func puede(_ accion: String) -> Bool { real.responde && control(accion).map { $0.decision != .deny } == true }
    func puede(alguna acciones: String...) -> Bool { acciones.contains { puede($0) } }
    /// It has things to do and none is for this person.
    var soloVer: Bool { real.responde && controles?.isEmpty == false && controles?.contains { $0.decision != .deny } == false }
    var motivo: String? { soloVer ? ControlCasa.motivo(controles?.first?.reason) : nil }

    /// The person is moving a control: shown at once, sent by `Casa.mandar` when they let go.
    func tantea(_ o: Orden) {
        if !arrastra { previo = pedido }
        arrastra = true
        pon(\.pedido, o.aplicada(a: pedido ?? real))
    }

    /// The drag was cancelled: back to what was on its way before it. Without a drag, nothing.
    func suelta() {
        guard arrastra else { return }
        arrastra = false
        if enviando || espera != nil, let previo, !real.cumple(previo) { pon(\.pedido, previo) } else { asienta() }
        previo = nil
    }

    /// What is on its way, under the finger if there is one.
    fileprivate func fija(_ e: Entidad?) { if arrastra { previo = e } else { pon(\.pedido, e) } }

    fileprivate func llega(_ nuevo: Entidad) {
        guard nuevo != real else { return }
        if nuevo.nombre != real.nombre || nuevo.clase != real.clase || nuevo.atr.icono != real.atr.icono { dibujo = Dibujo.de(nuevo) }
        real = nuevo
        pon(\.nombre, nuevo.nombre)
        pon(\.menor, nuevo.categoria != nil || nuevo.oculta)
        if aviso != .tarda { pon(\.aviso, nil) }
        if !arrastra, !enviando, let p = pedido, nuevo.cumple(p) { asienta() }
    }

    fileprivate func asienta() {
        espera?.cancel()
        espera = nil
        pon(\.pedido, nil)
    }

    /// By key path: an `inout` would tell those who look even when nothing changes.
    fileprivate func pon<T: Equatable>(_ k: ReferenceWritableKeyPath<Aparato, T>, _ v: T) { if self[keyPath: k] != v { self[keyPath: k] = v } }

    fileprivate func ponConsumo(_ a: Aparato?) { if consumo !== a { consumo = a } }
    fileprivate func ponControles(_ c: [ControlCasa]) {
        // A siren is heard by the neighbours too: it asks even where the gateway would not.
        pon(\.controles, real.dominio != "siren" ? c : c.map { $0.action == "turn_on" && $0.decision == .allow ? ControlCasa($0.action, .confirm) : $0 })
    }
}

struct Estancia: Equatable, Identifiable {
    /// The area, or empty for what has none.
    let id: String
    let nombre: String
    /// Every entity there, lights first. `inicio`: the ones worth seeing every day.
    var todos: [String]
    var inicio: [String]
}

/// Inicio's first glance.
struct ResumenCasa: Equatable {
    struct Sala: Equatable, Identifiable {
        let id: String
        let nombre: String
        var malos = 0
        var luces = 0
        var abiertos: [String] = []
    }
    var malos: [String] = []
    var luces = 0
    /// Lights on that this person may turn off.
    var apagables = 0
    var temperatura: (Double, String)?
    var salas: [Sala] = []

    static func == (a: Self, b: Self) -> Bool {
        a.malos == b.malos && a.luces == b.luces && a.apagables == b.apagables && a.salas == b.salas
            && a.temperatura?.0 == b.temperatura?.0 && a.temperatura?.1 == b.temperatura?.1
    }
}

/// The house live, only while it is on screen (`seguir`).
@Observable
final class Casa {
    /// One for the window: leaving Casa and coming back shows the last photo at once. It is bound to
    /// an account (`cuenta`) and never shown to another.
    static let comun = Casa()

    enum Conexion: Equatable { case conectando, viva, caida, prohibida }
    struct Aviso: Equatable {
        let id = UUID()
        let texto: String
        var fallo: String?
        var boton: String?
        var accion: (() -> Void)?
        static func == (a: Self, b: Self) -> Bool { a.id == b.id }
    }

    private(set) var cuenta: String?
    private(set) var conexion = Conexion.conectando
    /// Home Assistant as the gateway sees it (`ready`…); `nil` until it says.
    private(set) var ha: String?
    private(set) var hayFoto = false
    private(set) var estancias: [Estancia] = []
    /// Every scene of the house, by name.
    private(set) var escenas: [String] = []
    private(set) var resumen = ResumenCasa()
    /// What a group of orders did, at the foot of the page. It expires here, not in the view: a way
    /// back seen hours later would undo something else.
    var aviso: Aviso? {
        didSet {
            caduca?.cancel()
            guard aviso != nil else { return }
            caduca = Task {
                try? await Task.sleep(for: avisoDura)
                if !Task.isCancelled { aviso = nil }
            }
        }
    }

    @ObservationIgnored private(set) var aparatos: [String: Aparato] = [:]
    @ObservationIgnored private var foto = FotoCasa()
    @ObservationIgnored private(set) var pasarela: (any PuertaCasa)?
    @ObservationIgnored private var vueltaControles = 0
    @ObservationIgnored private var vueltaPoliticas = 0
    @ObservationIgnored private var caduca: Task<Void, Never>?
    @ObservationIgnored private var ultimoSuceso = ContinuousClock.now
    @ObservationIgnored var esperaBase = 1.0
    @ObservationIgnored var avisoDura = Duration.seconds(8)
    /// A little over what the gateway takes to send the next photo.
    @ObservationIgnored var caducaFoto = Duration.seconds(30)

    /// Shown, but no longer true for sure: nothing is offered meanwhile.
    var vieja: Bool { hayFoto && (conexion != .viva || sinHA) }
    var sinHA: Bool { Self.falta(ha) }
    private static func falta(_ ha: String?) -> Bool { ha != nil && ha != "ready" && ha != "syncing" }

    /// The account may handle the house (`house.control`).
    var manda = false { didSet { if manda != oldValue, hayFoto { Task { await leerControles() } } } }
    /// The account may say what is done with each device (`settings` and `house.open`).
    var gestiona = false {
        didSet {
            guard gestiona != oldValue else { return }
            vueltaPoliticas += 1
            poner(\.politicas, nil)
            if gestiona, hayFoto { Task { await leerPoliticas() } }
        }
    }
    /// `nil`: not known, or not for this account.
    private(set) var politicas: PoliticasCasa?
    enum Guardado: Equatable { case va(ModoCasa), hecho, fallo(String) }
    /// How saving each one went: it outlives the popover it was asked from.
    private(set) var guardados: [String: Guardado] = [:]
    /// A card just jumped to, marked for a moment.
    private(set) var mirada: String?
    /// The role lets one speak through the house's devices, but this session is from before that.
    private(set) var sesionSinVoz = false
    @ObservationIgnored private var enganchada = false
    @ObservationIgnored private var movida: AsyncStream<Void>.Continuation?

    func aparato(_ id: String) -> Aparato? { aparatos[id] }

    /// Offered now: the account, the house and the gateway's own list say so.
    func puede(_ a: Aparato, _ accion: String) -> Bool { manda && !vieja && a.puede(accion) }

    /// Nothing of one account reaches the next, even if it changes with Casa out of sight.
    func enganchar(_ link: AgentLink) {
        poner(\.manda, link.puede("house.control"))
        poner(\.gestiona, link.puede("settings") && link.puede("house.open"))
        guard !enganchada else { return }
        enganchada = true
        let antes = link.alCambiarCuenta
        link.alCambiarCuenta = { [weak self] in antes(); self?.vaciar() }
    }

    /// What it could not read stays as it was: nothing is offered by guess.
    func mirarSesion() async {
        guard let pasarela else { return }
        let de = cuenta
        guard let yo = try? await pasarela.yoCasa() else { return }
        let roles = yo.user.role == "owner" ? nil : try? await pasarela.rolesCasa()
        guard cuenta == de else { return }
        poner(\.sesionSinVoz, yo.faltaEnSesion("house.announce", alcance: "home:announce", roles: roles))
    }

    /// Something that can be handled has moved, or a new photo came (every 25 s or so): an order may
    /// be behind it. For one page at a time; several together are one.
    func movimientos() -> AsyncStream<Void> {
        let (avisos, c) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        movida?.finish()
        movida = c
        return avisos
    }

    func mirar(_ id: String) {
        mirada = id
        Task {
            try? await Task.sleep(for: .seconds(1.2))
            if mirada == id { mirada = nil }
        }
    }

    // MARK: The stream

    /// Reads the house until the task is cancelled (the screen goes away). The gateway closes every
    /// 25 s or so and starts with a new photo: opened again at once. A failure waits 1, 2, 4… 30 s.
    func seguir(_ puerta: any PuertaCasa, cuenta nueva: String) async {
        if cuenta != nueva { vaciar(); cuenta = nueva }
        pasarela = puerta
        // What is on screen from before stays old until the gateway says otherwise.
        if !hayFoto || (conexion == .viva && ContinuousClock.now - ultimoSuceso > caducaFoto) { poner(\.conexion, .conectando) }
        // Without a photo, the first one asks for them.
        if hayFoto { Task { await leerControles() }; Task { await leerPoliticas() } }
        var fallos = 0
        while !Task.isCancelled {
            let inicio = ContinuousClock.now
            var llego = false
            do {
                for try await s in LectorSSE.sucesos(puerta.flujoCasa()) {
                    if Task.isCancelled { return }
                    llego = true
                    fallos = 0
                    ultimoSuceso = .now
                    recibir(s)
                    if poneAlDia(s) { poner(\.conexion, .viva) }
                }
                if Task.isCancelled { return }
                guard llego else { throw FalloPasarela.ilegible }
                // Normal. One that lasts nothing is not asked for in a tight loop.
                if ContinuousClock.now - inicio < .seconds(esperaBase) { try? await Task.sleep(for: .seconds(esperaBase)) }
            } catch {
                if Task.isCancelled { return }
                if case FalloPasarela.rechazado(let n, _) = error, n == 401 || n == 403 {
                    vaciar()
                    cuenta = nueva
                    poner(\.conexion, .prohibida)
                    return
                }
                fallos += 1
                // The first one is often a hiccup: said only if the next one fails too.
                if fallos > 1 || !hayFoto { poner(\.conexion, .caida) }
                try? await Task.sleep(for: .seconds(Self.espera(fallos, base: esperaBase)))
            }
        }
    }

    /// An old photo is not good again until the next one, or until the gateway says there is none to send.
    private func poneAlDia(_ s: SucesoCasa) -> Bool {
        switch s {
        case .foto: true
        case .estado(let e): !hayFoto || Self.falta(e)
        default: !hayFoto
        }
    }

    static func espera(_ fallos: Int, base: Double = 1) -> Double { min(30, base * pow(2, Double(min(fallos, 10) - 1))) }

    /// The agent went away: what is on screen is the last that was known.
    func sinAgente() { if hayFoto { poner(\.conexion, .caida) } }

    func vaciar() {
        for a in aparatos.values {
            a.cola.removeAll()
            a.espera?.cancel()
        }
        aparatos = [:]
        foto = FotoCasa()
        cuenta = nil
        vueltaControles += 1
        vueltaPoliticas += 1
        poner(\.politicas, nil)
        poner(\.guardados, [:])
        poner(\.sesionSinVoz, false)
        poner(\.ha, nil)
        poner(\.hayFoto, false)
        poner(\.estancias, [])
        poner(\.escenas, [])
        poner(\.resumen, ResumenCasa())
        poner(\.aviso, nil)
    }

    func recibir(_ s: SucesoCasa) {
        switch s {
        case .estado(let e):
            poner(\.ha, e)
            // Turned off in Home Assistant on purpose: nothing of the house stays on screen.
            if e == "disabled", hayFoto {
                let c = cuenta
                vaciar()
                cuenta = c
                poner(\.ha, e)
            }
        case .foto(let f):
            recibir(f)
            movida?.yield()
        case .cambio(let id, let estado, let cuando, let atr):
            guard let a = aparatos[id] else { return } // one the photo did not have comes in the next photo
            var e = a.real
            e.estado = estado
            e.cambio = cuando ?? e.cambio
            e.atr = atr
            guard e != a.real else { return }
            a.llega(e)
            if a.controles?.isEmpty == false { movida?.yield() }
            resumir()
        case .quitada(let id):
            guard aparatos[id] != nil else { return }
            foto.entidades.removeAll { $0.id == id }
            aparatos[id] = nil
            ordenar()
        }
    }

    private func recibir(_ f: FotoCasa) {
        let igual = hayFoto && f.areas == foto.areas && f.plantas == foto.plantas && f.entidades.count == foto.entidades.count
            && zip(f.entidades, foto.entidades).allSatisfy(Self.mismoSitio)
        foto = f
        var vivos: [String: Aparato] = [:]
        vivos.reserveCapacity(f.entidades.count)
        for e in f.entidades {
            if let a = aparatos[e.id] { a.llega(e); vivos[e.id] = a } else { vivos[e.id] = Aparato(e) }
        }
        aparatos = vivos
        poner(\.hayFoto, true)
        if igual { resumir() } else { ordenar() }
        if !igual || vivos.values.contains(where: { $0.controles == nil }) { Task { await leerControles() } }
        if !igual || politicas == nil { Task { await leerPoliticas() } }
    }

    /// Nothing that decides where each thing goes has changed.
    private static func mismoSitio(_ a: Entidad, _ b: Entidad) -> Bool {
        a.id == b.id && a.nombre == b.nombre && a.area == b.area && a.dispositivo == b.dispositivo && a.clase == b.clase
            && a.oculta == b.oculta && a.categoria == b.categoria
    }

    func leerControles() async {
        guard let pasarela else { return }
        vueltaControles += 1
        let mia = vueltaControles
        guard let c = try? await pasarela.controlesCasa(), mia == vueltaControles else { return }
        for a in aparatos.values { a.ponControles(c.porEntidad[a.id] ?? []) }
        resumir()
    }

    // MARK: What each device lets one do

    /// A failure leaves what was known: nothing else depends on it.
    func leerPoliticas() async {
        guard gestiona, let pasarela else { return }
        vueltaPoliticas += 1
        let mia = vueltaPoliticas
        guard let p = try? await pasarela.politicasCasa(), mia == vueltaPoliticas else { return }
        poner(\.politicas, p)
    }

    /// What shows is always what is kept: it changes when the gateway has taken it.
    func clasificar(_ id: String, _ m: ModoCasa) async {
        if case .va? = guardados[id] { return }
        guard gestiona, let pasarela, politicas != nil else { return }
        let de = cuenta
        guardados[id] = .va(m)
        var fallo: FalloPasarela?
        do throws(FalloPasarela) { try await pasarela.clasificarCasa(id, m) } catch { fallo = error }
        guard cuenta == de, gestiona else { return guardados[id] = nil }
        // Taken: it shows even if reading it back fails.
        if fallo == nil, var p = politicas { p.acepta(id, m); poner(\.politicas, p) }
        await leerPoliticas()
        await leerControles()
        guard cuenta == de, gestiona else { return guardados[id] = nil }
        // What is kept now has the last word: an answer that was lost may have been a yes.
        if let fallo, politicas?.guardadas[id] ?? .catalogo != m { return guardados[id] = .fallo(Self.motivoGuardar(fallo)) }
        guardados[id] = .hecho
        Task {
            try? await Task.sleep(for: avisoDura)
            if guardados[id] == .hecho { guardados[id] = nil }
        }
    }

    static func motivoGuardar(_ f: FalloPasarela) -> String {
        switch f {
        case .rechazado(_, "not_classifiable"): "Este aparato no puede ser «Cotidiano»."
        case .rechazado(_, "no_registry_id"): "Home Assistant no lo tiene registrado, así que no se puede marcar «Cotidiano»."
        case .rechazado(_, "missing_scope"): "Ahora no tienes permiso para cambiarlo."
        case .rechazado(_, "entity_not_found"), .rechazado(_, "ha_unavailable"): texto(f)
        case _ where f.incierta: "Fogar no ha contestado: mira cómo ha quedado antes de repetirlo."
        default: f.texto
        }
    }

    /// What asks for leave only because Fogar does not know what it does, by name. Also scenes.
    var sinClasificar: [Aparato] {
        guard hayFoto, let p = politicas else { return [] }
        return p.sinClasificar.compactMap(aparato).sorted {
            let o = $0.nombre.localizedStandardCompare($1.nombre)
            return o == .orderedSame ? $0.id < $1.id : o == .orderedAscending
        }
    }
    /// Kept for what is hidden or gone, or a «Cotidiano» that no longer holds: it could count again.
    var politicasSueltas: [(id: String, nombre: String, modo: ModoCasa)] {
        guard hayFoto, let p = politicas else { return [] }
        return p.guardadas.filter { id, _ in aparato(id).map(\.real.oculta) ?? true || p.modo(id) == .catalogo }
            .map { ($0.key, aparato($0.key)?.nombre ?? TextosCasa.nombreDeId($0.key), $0.value) }.sorted { ($0.nombre, $0.id) < ($1.nombre, $1.id) }
    }
    /// It has something to say about it: something to do, or something kept.
    func clasificable(_ a: Aparato) -> Bool {
        politicas.map { a.controles?.isEmpty == false || $0.guardadas[a.id] != nil || $0.clasificables.contains(a.id) || $0.sinClasificar.contains(a.id) } == true
    }
    func sala(_ a: Aparato) -> String? { estancias.first { $0.id == (a.real.area ?? "") }?.nombre }

    // MARK: What goes where

    private func ordenar() {
        let planta = Dictionary(foto.plantas.map { ($0.floor_id, $0.level ?? 0) }, uniquingKeysWith: { a, _ in a })
        var salas = foto.areas.enumerated().sorted {
            let a = $0.element.floor_id.flatMap { planta[$0] } ?? .infinity, b = $1.element.floor_id.flatMap { planta[$0] } ?? .infinity
            return a == b ? $0.offset < $1.offset : a < b
        }.map { Estancia(id: $0.element.area_id, nombre: $0.element.name, todos: [], inicio: []) }
        salas.append(Estancia(id: "", nombre: "Sin habitación", todos: [], inicio: []))
        let sitio = Dictionary(salas.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })

        // A plug's own power goes inside its card.
        var vatios: [String: Aparato] = [:]
        for a in aparatos.values where a.dibujo == .contador && a.real.clase == "power" {
            if let d = a.real.dispositivo { vatios[d] = a }
        }
        var dentro: Set<String> = []
        for a in aparatos.values {
            let c = a.real.dominio == "switch" ? a.real.dispositivo.flatMap { vatios[$0] } : nil
            a.ponConsumo(c)
            if let c { dentro.insert(c.id) }
        }
        var es: [Aparato] = []
        let orden = foto.entidades.compactMap { aparatos[$0.id] }.sorted {
            let a = $0.dibujo.orden, b = $1.dibujo.orden
            return a == b ? $0.real.nombre.localizedStandardCompare($1.real.nombre) == .orderedAscending : a < b
        }
        for a in orden {
            if a.real.dominio == "scene" { es.append(a); continue }
            let k = a.real.area.flatMap { sitio[$0] } ?? salas.count - 1
            salas[k].todos.append(a.id)
            if a.dibujo.enInicio(a.real), !a.real.oculta, a.real.categoria == nil, !dentro.contains(a.id) { salas[k].inicio.append(a.id) }
        }
        poner(\.estancias, salas.filter { !$0.todos.isEmpty })
        poner(\.escenas, es.map(\.id))
        resumir()
    }

    private func resumir() {
        var r = ResumenCasa()
        for s in estancias {
            for id in s.todos {
                if let a = aparatos[id], a.real.esLuz, a.e.encendida, a.control("turn_off")?.decision == .allow { r.apagables += 1 }
            }
            guard !s.inicio.isEmpty else { continue }
            var sala = ResumenCasa.Sala(id: s.id, nombre: s.nombre)
            for id in s.inicio {
                guard let a = aparatos[id] else { continue }
                let e = a.e
                if !e.responde { sala.malos += 1; r.malos.append(id) }
                if e.esLuz, e.encendida { sala.luces += 1 }
                if a.dibujo == .puerta, e.estado == "on" { sala.abiertos.append(id) }
                if r.temperatura == nil, a.dibujo == .termometro, let n = e.numero, !Dibujo.fueraDeCasa(e) { r.temperatura = (n, s.nombre) }
            }
            r.luces += sala.luces
            r.salas.append(sala)
        }
        poner(\.resumen, r)
    }

    private func poner<T: Equatable>(_ k: ReferenceWritableKeyPath<Casa, T>, _ v: T) { if self[keyPath: k] != v { self[keyPath: k] = v } }

    // MARK: Orders

    /// One order at a time for each entity; a newer one of the same kind takes the place of the one
    /// that waits.
    func mandar(_ a: Aparato, _ o: Orden, confirmada: Bool = false, fin: @escaping (Aparato.Fin) -> Void = { _ in }) {
        guard aparatos[a.id] === a else { return fin(.fallo) } // of another account, or gone from the house
        a.pregunta = nil
        let decision = a.control(o.accion)?.decision
        guard manda, !vieja, a.real.responde, decision == .allow || (decision == .confirm && confirmada) else {
            if decision == .confirm, manda, !vieja, a.real.responde { a.pregunta = o }
            if a.arrastra { a.suelta() } else if !a.enviando { a.asienta() }
            return fin(.fallo)
        }
        a.arrastra = false
        a.previo = nil
        a.espera?.cancel()
        a.espera = nil
        a.pon(\.aviso, nil)
        a.ultima = o
        a.pon(\.pedido, o.aplicada(a: a.e))
        for vieja in a.cola where vieja.orden.mismaClase(o) { vieja.fin(.sustituida) }
        a.cola.removeAll { $0.orden.mismaClase(o) }
        a.cola.append((o, confirmada, fin))
        resumir()
        guard !a.enviando else { return }
        a.enviando = true
        Task { await vaciarCola(a) }
    }

    func repetir(_ a: Aparato) { if let o = a.ultima, a.puedeRepetir { mandar(a, o) } }

    private func vaciarCola(_ a: Aparato) async {
        defer { a.enviando = false }
        while !a.cola.isEmpty, let pasarela {
            let (o, confirmada, fin) = a.cola.removeFirst()
            let lento = Task {
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled { a.pon(\.aviso, .tarda) }
            }
            var fallo: FalloPasarela?
            do throws(FalloPasarela) { try await pasarela.ordenCasa(a.id, o.cuerpo(confirmado: confirmada)) } catch { fallo = error }
            lento.cancel()
            guard aparatos[a.id] === a else { return fin(.fallo) } // another account, or gone from the house
            a.pon(\.aviso, nil)
            if let fallo {
                // The newer ones still go, and only the last one is worth a word.
                a.fija(a.cola.isEmpty ? nil : a.cola.reduce(a.real) { $1.orden.aplicada(a: $0) })
                falla(a, o, fallo, confirmada, ultima: a.cola.isEmpty)
                resumir()
                fin(Self.dudoso(fallo) ? .duda : .fallo)
                continue
            }
            fin(.hecha)
        }
        guard let p = a.arrastra ? a.previo : a.pedido else { return }
        if a.real.cumple(p) { a.fija(nil); resumir() } else { esperar(a) }
    }

    /// Home Assistant took it: what was asked stays in sight until the house says so, or a few
    /// seconds, whatever comes first. A blind that is still moving is given its time.
    private func esperar(_ a: Aparato) {
        a.espera?.cancel()
        a.espera = Task {
            for _ in 0..<15 {
                try? await Task.sleep(for: .seconds(4))
                if Task.isCancelled { return }
                if a.real.estado != "opening", a.real.estado != "closing" { break }
            }
            guard !a.enviando else { return }
            a.espera = nil
            a.fija(nil)
            resumir()
        }
    }

    private func falla(_ a: Aparato, _ o: Orden, _ f: FalloPasarela, _ confirmada: Bool, ultima: Bool) {
        if case .rechazado(let n, _) = f, [403, 404, 409, 422].contains(n) { Task { await leerControles() } }
        guard ultima else { return }
        switch f {
        case .rechazado(409, "confirmation_required") where !confirmada:
            a.pregunta = o // marked as delicate since the last look
        case _ where Self.dudoso(f): a.pon(\.aviso, .duda)
        default: a.pon(\.aviso, .fallo(Self.texto(f)))
        }
    }

    /// It may have happened all the same.
    private static func dudoso(_ f: FalloPasarela) -> Bool {
        if case .rechazado(504, _) = f { true } else { f.incierta }
    }

    static func texto(_ f: FalloPasarela) -> String {
        switch f {
        case .rechazado(_, "action_not_allowed"), .rechazado(_, "missing_scope"): "Ahora no tienes permiso para cambiarlo."
        case .rechazado(_, "entity_not_found"): "Ya no está en Home Assistant."
        case .rechazado(_, "unsupported_action"), .rechazado(_, "invalid_params"): "Este aparato no admite ese cambio."
        case .rechazado(_, "ha_unavailable"): "Home Assistant no está conectado ahora."
        case .rechazado(_, "audit_unavailable"): "Fogar no ha podido apuntarlo, así que no lo ha hecho."
        case .rechazado(502, _): "Home Assistant ha rechazado la orden."
        default: f.texto
        }
    }

    // MARK: Many at once

    func luces(_ ids: [String]) -> [Aparato] { ids.compactMap { aparatos[$0] }.filter(\.esLuz) }

    /// The lights that are on and go off without asking.
    func apagar(_ ids: [String], todaLaCasa: Bool = false) {
        let l = luces(ids).filter { $0.e.encendida && $0.control("turn_off")?.decision == .allow }
        tanda(l.map { ($0, Orden(accion: "turn_off")) }) { bien, total in
            (bien == total ? (bien == 1 ? "Apagada 1 luz" : "Apagadas \(bien) luces") : "Apagadas \(bien) de \(total) luces")
                + (todaLaCasa ? " de toda la casa." : ".")
        }
    }

    func brillo(_ luces: [Aparato], _ pct: Double) {
        tanda(luces.map { ($0, .brillo(pct)) }) { bien, total in "\(bien == total ? "\(bien)" : "\(bien) de \(total)") \(total == 1 ? "luz" : "luces") al \(Int(pct)) %." }
    }

    private func tanda(_ ordenes: [(Aparato, Orden)], _ dice: @escaping (Int, Int) -> String) {
        let ordenes = ordenes.filter { aparatos[$0.0.id] === $0.0 }, de = cuenta
        guard !ordenes.isEmpty else { return }
        let antes = ordenes.map { ($0.0, $0.0.real) }
        var quedan = ordenes.count
        var como: [String: Aparato.Fin] = [:]
        for (a, o) in ordenes {
            mandar(a, o) { [weak self] f in
                como[a.id] = f
                quedan -= 1
                guard quedan == 0, let self, cuenta == de else { return }
                let las = { (f: Aparato.Fin) -> [String] in ordenes.map(\.0).filter { como[$0.id] == f }.map { $0.real.nombre } }
                let bien = las(.hecha).count, mal = las(.fallo), dudas = las(.duda)
                // All replaced: the newer order speaks for itself.
                guard bien + mal.count + dudas.count > 0 else { return }
                let peros = (mal.isEmpty ? [] : ["\(TextosCasa.lista(mal)): sin cambiar."])
                    + (dudas.isEmpty ? [] : ["\(TextosCasa.lista(dudas)): no sabemos si \(dudas.count == 1 ? "ha" : "han") cambiado."])
                // Putting back one that did not change does no harm.
                let vuelven = antes.filter { como[$0.0.id] == .hecha || como[$0.0.id] == .duda }
                aviso = Aviso(texto: bien + mal.count == 0 ? "La casa no ha contestado." : dice(bien, bien + mal.count),
                              fallo: peros.isEmpty ? nil : peros.joined(separator: " "),
                              boton: vuelven.isEmpty ? nil : "Deshacer") { [weak self] in
                    for (a, e) in vuelven { self?.mandar(a, .volverA(e)) }
                }
            }
        }
    }

    func lanzar(_ escena: Aparato, confirmada: Bool = false) {
        let de = cuenta
        mandar(escena, Orden(accion: "turn_on"), confirmada: confirmada) { [weak self] f in
            guard let self, cuenta == de, f != .sustituida else { return }
            // Known beforehand or said by the gateway (409): its cell has no room to ask.
            if escena.pregunta != nil {
                escena.pregunta = nil
                aviso = Aviso(texto: "¿Poner «\(escena.real.nombre)»?", boton: "Sí, ponerla") { [weak self] in self?.lanzar(escena, confirmada: true) }
            } else {
                aviso = f == .hecha ? Aviso(texto: "«\(escena.real.nombre)», en marcha.")
                    : Aviso(texto: "«\(escena.real.nombre)»:", fallo: f == .duda ? "no sabemos si se ha puesto." : "no se ha puesto.")
            }
        }
    }
}

/// What is asked of the house; the tests bring their own.
nonisolated protocol PuertaCasa: Sendable {
    func flujoCasa() -> AsyncThrowingStream<String, Error>
    func controlesCasa() async throws(FalloPasarela) -> ControlesCasa
    func ordenCasa(_ id: String, _ cuerpo: sending [String: Any]) async throws(FalloPasarela)
    func politicasCasa() async throws(FalloPasarela) -> PoliticasCasa
    func clasificarCasa(_ id: String, _ m: ModoCasa) async throws(FalloPasarela)
    func hechosCasa(antes: Int?) async throws(FalloPasarela) -> HojaHechos
    func aparatosHogar() async throws(FalloPasarela) -> [AparatoHogar]
    func decirCasa(_ id: String, _ texto: String) async throws(FalloPasarela)
    func yoCasa() async throws(FalloPasarela) -> Yo
    func rolesCasa() async throws(FalloPasarela) -> Roles
}

nonisolated extension Pasarela: PuertaCasa {
    func flujoCasa() -> AsyncThrowingStream<String, Error> { flujo(.houseStream) }
    func controlesCasa() async throws(FalloPasarela) -> ControlesCasa { try await leer(ControlesCasa.self, .houseControls) }
    func ordenCasa(_ id: String, _ cuerpo: sending [String: Any]) async throws(FalloPasarela) { try await pedir(.houseAction, id: id, cuerpo: cuerpo) }
    func politicasCasa() async throws(FalloPasarela) -> PoliticasCasa { try await leer(PoliticasCasa.self, .housePolicies) }

    func clasificarCasa(_ id: String, _ m: ModoCasa) async throws(FalloPasarela) {
        if m == .catalogo { try await pedir(.housePolicyDelete, id: id) } else { try await pedir(.housePolicySet, id: id, cuerpo: ["mode": m.rawValue]) }
    }
    func hechosCasa(antes: Int?) async throws(FalloPasarela) -> HojaHechos { try await leer(HojaHechos.self, .houseActivity, id: antes.map(String.init)) }
    func aparatosHogar() async throws(FalloPasarela) -> [AparatoHogar] { try await leer([AparatoHogar].self, .devices) }
    func decirCasa(_ id: String, _ texto: String) async throws(FalloPasarela) {
        try await pedir(.deviceSay, id: id, cuerpo: ["text": texto])
    }
    func yoCasa() async throws(FalloPasarela) -> Yo { try await leer(Yo.self, .me) }
    func rolesCasa() async throws(FalloPasarela) -> Roles { try await leer(Roles.self, .roles) }
}

/// A value being chosen by hand or with the arrows: sent once, when the hand lets go, the arrows stop
/// or the control goes away.
@Observable
final class Tanteo {
    private(set) var valor: Double?
    @ObservationIgnored private var manda: ((Double) -> Void)?
    @ObservationIgnored private var espera: Task<Void, Never>?

    func mueve(_ v: Double, manda: @escaping (Double) -> Void) {
        espera?.cancel()
        if valor != v { valor = v }
        self.manda = manda
    }
    func tecla(_ v: Double, manda: @escaping (Double) -> Void) {
        mueve(v, manda: manda)
        espera = Task {
            try? await Task.sleep(for: .milliseconds(350))
            if !Task.isCancelled { suelta() }
        }
    }
    func suelta() {
        let v = valor, m = manda
        olvida()
        if let v { m?(v) }
    }
    func olvida() {
        espera?.cancel()
        if valor != nil { valor = nil }
        manda = nil
    }
}
