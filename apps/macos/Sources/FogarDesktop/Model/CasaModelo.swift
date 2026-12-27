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

    nonisolated let id: String
    fileprivate(set) var real: Entidad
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
    @ObservationIgnored fileprivate var enviando = false
    @ObservationIgnored fileprivate var cola: [(orden: Orden, confirmada: Bool, fin: (Bool) -> Void)] = []
    @ObservationIgnored fileprivate var ultima: Orden?
    @ObservationIgnored fileprivate var espera: Task<Void, Never>?

    init(_ e: Entidad) {
        id = e.id
        real = e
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
        arrastra = true
        pon(&pedido, o.aplicada(a: pedido ?? real))
    }

    /// The drag was cancelled.
    func suelta() {
        arrastra = false
        if !enviando { pon(&pedido, nil) }
    }

    fileprivate func llega(_ nuevo: Entidad) {
        guard nuevo != real else { return }
        if nuevo.nombre != real.nombre || nuevo.clase != real.clase || nuevo.atr.icono != real.atr.icono { dibujo = Dibujo.de(nuevo) }
        real = nuevo
        if aviso != .tarda { pon(&aviso, nil) }
        if !arrastra, !enviando, let p = pedido, nuevo.cumple(p) { asienta() }
    }

    fileprivate func asienta() {
        espera?.cancel()
        espera = nil
        pon(&pedido, nil)
    }

    fileprivate func pon<T: Equatable>(_ donde: inout T, _ v: T) { if donde != v { donde = v } }

    fileprivate func ponConsumo(_ a: Aparato?) { if consumo !== a { consumo = a } }
    fileprivate func ponControles(_ c: [ControlCasa]?) { pon(&controles, c) }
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
    /// What a group of orders did, at the foot of the page.
    var aviso: Aviso?

    @ObservationIgnored private(set) var aparatos: [String: Aparato] = [:]
    @ObservationIgnored private var foto = FotoCasa()
    @ObservationIgnored private var pasarela: (any PuertaCasa)?
    @ObservationIgnored private var vueltaControles = 0
    @ObservationIgnored var esperaBase = 1.0

    /// Shown, but no longer true for sure: nothing is offered meanwhile.
    var vieja: Bool { hayFoto && (conexion == .caida || (ha != nil && ha != "ready" && ha != "syncing")) }

    /// The account may handle the house (`house.control`).
    var manda = false
    /// A card just jumped to, marked for a moment.
    private(set) var mirada: String?
    @ObservationIgnored private var enganchada = false

    func aparato(_ id: String) -> Aparato? { aparatos[id] }

    /// Offered now: the account, the house and the gateway's own list say so.
    func puede(_ a: Aparato, _ accion: String) -> Bool { manda && !vieja && a.puede(accion) }

    /// Nothing of one account reaches the next, even if it changes with Casa out of sight.
    func enganchar(_ link: AgentLink) {
        poner(\.manda, link.puede("house.control"))
        guard !enganchada else { return }
        enganchada = true
        let antes = link.alCambiarCuenta
        link.alCambiarCuenta = { [weak self] in antes(); self?.vaciar() }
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
        if !hayFoto { poner(\.conexion, .conectando) }
        var fallos = 0
        while !Task.isCancelled {
            let inicio = ContinuousClock.now
            var llego = false
            do {
                for try await s in LectorSSE.sucesos(puerta.flujoCasa()) {
                    if Task.isCancelled { return }
                    llego = true
                    fallos = 0
                    poner(\.conexion, .viva)
                    recibir(s)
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
        case .foto(let f): recibir(f)
        case .cambio(let id, let estado, let cuando, let atr):
            guard let a = aparatos[id] else { return } // one the photo did not have comes in the next photo
            var e = a.real
            e.estado = estado
            e.cambio = cuando ?? e.cambio
            e.atr = atr
            guard e != a.real else { return }
            a.llega(e)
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
    /// that waits. `fin`: whether the house took it.
    func mandar(_ a: Aparato, _ o: Orden, confirmada: Bool = false, fin: @escaping (Bool) -> Void = { _ in }) {
        a.arrastra = false
        a.pregunta = nil
        let decision = a.control(o.accion)?.decision
        guard manda, !vieja, a.real.responde, decision == .allow || (decision == .confirm && confirmada) else {
            if decision == .confirm, manda, !vieja, a.real.responde { a.pregunta = o }
            if !a.enviando { a.asienta() }
            return fin(false)
        }
        a.espera?.cancel()
        a.pon(&a.aviso, nil)
        a.ultima = o
        a.pon(&a.pedido, o.aplicada(a: a.e))
        for vieja in a.cola where vieja.orden.accion == o.accion { vieja.fin(false) }
        a.cola.removeAll { $0.orden.accion == o.accion }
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
                if !Task.isCancelled { a.pon(&a.aviso, .tarda) }
            }
            var fallo: FalloPasarela?
            do throws(FalloPasarela) { try await pasarela.ordenCasa(a.id, o.cuerpo(confirmado: confirmada)) } catch { fallo = error }
            lento.cancel()
            guard aparatos[a.id] === a else { return fin(false) } // another account, or gone from the house
            a.pon(&a.aviso, nil)
            if let fallo {
                let sigue = a.cola
                a.cola.removeAll()
                if !a.arrastra { a.asienta() }
                falla(a, o, fallo, confirmada)
                resumir()
                fin(false)
                sigue.forEach { $0.fin(false) }
                return
            }
            fin(true)
        }
        guard !a.arrastra, let p = a.pedido else { return }
        if a.real.cumple(p) { a.asienta(); resumir() } else { esperar(a) }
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
            guard !a.arrastra, !a.enviando else { return }
            a.pon(&a.pedido, nil)
            resumir()
        }
    }

    private func falla(_ a: Aparato, _ o: Orden, _ f: FalloPasarela, _ confirmada: Bool) {
        switch f {
        case .rechazado(409, "confirmation_required") where !confirmada:
            a.pregunta = o // marked as delicate since the last look
            Task { await leerControles() }
        case .rechazado(504, _), .sinRespuesta, .sinConexion: a.pon(&a.aviso, .duda)
        default:
            a.pon(&a.aviso, .fallo(Self.texto(f)))
            if case .rechazado(let n, _) = f, [403, 404, 409, 422].contains(n) { Task { await leerControles() } }
        }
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

    func luces(_ ids: [String]) -> [Aparato] { ids.compactMap { aparatos[$0] }.filter(\.real.esLuz) }

    /// The lights that are on and go off without asking.
    func apagar(_ ids: [String], todaLaCasa: Bool = false) {
        let l = luces(ids).filter { $0.e.encendida && $0.control("turn_off")?.decision == .allow }
        tanda(l.map { ($0, Orden(accion: "turn_off")) }) { bien, total in
            (bien == total ? (bien == 1 ? "Apagada 1 luz" : "Apagadas \(bien) luces") : "Apagadas \(bien) de \(total) luces")
                + (todaLaCasa ? " de toda la casa." : ".")
        }
    }

    func brillo(_ luces: [Aparato], _ pct: Double) {
        tanda(luces.map { ($0, .brillo(pct)) }) { bien, total in "\(bien == total ? "\(bien)" : "\(bien) de \(total)") luces al \(Int(pct)) %." }
    }

    private func tanda(_ ordenes: [(Aparato, Orden)], _ dice: @escaping (Int, Int) -> String) {
        guard !ordenes.isEmpty else { return }
        let antes = ordenes.map { ($0.0, $0.0.real) }
        var quedan = ordenes.count
        var bien: Set<String> = []
        for (a, o) in ordenes {
            mandar(a, o) { [weak self] si in
                if si { bien.insert(a.id) }
                quedan -= 1
                guard quedan == 0, let self else { return }
                let mal = ordenes.map(\.0).filter { !bien.contains($0.id) }.map(\.real.nombre)
                let vuelven = antes.filter { bien.contains($0.0.id) }
                aviso = Aviso(texto: dice(bien.count, ordenes.count),
                              fallo: mal.isEmpty ? nil : "\(TextosCasa.lista(mal)): sin cambiar.",
                              boton: vuelven.isEmpty ? nil : "Deshacer") { [weak self] in
                    for (a, e) in vuelven { self?.mandar(a, .volverA(e)) }
                }
            }
        }
    }

    func lanzar(_ escena: Aparato) {
        let o = Orden(accion: "turn_on")
        func va(_ confirmada: Bool) {
            mandar(escena, o, confirmada: confirmada) { [weak self] si in
                guard let self, escena.pregunta == nil else { return }
                aviso = si ? Aviso(texto: "«\(escena.real.nombre)», en marcha.")
                    : Aviso(texto: "«\(escena.real.nombre)»:", fallo: escena.aviso == .duda ? "no sabemos si se ha puesto." : "no se ha puesto.")
            }
        }
        va(false)
        if escena.pregunta != nil {
            escena.pregunta = nil
            aviso = Aviso(texto: "¿Poner «\(escena.real.nombre)»?", boton: "Sí, ponerla") { va(true) }
        }
    }
}

/// The three calls of the house; the tests bring their own.
nonisolated protocol PuertaCasa: Sendable {
    func flujoCasa() -> AsyncThrowingStream<String, Error>
    func controlesCasa() async throws(FalloPasarela) -> ControlesCasa
    func ordenCasa(_ id: String, _ cuerpo: sending [String: Any]) async throws(FalloPasarela)
}

nonisolated extension Pasarela: PuertaCasa {
    func flujoCasa() -> AsyncThrowingStream<String, Error> { flujo(.houseStream) }
    func controlesCasa() async throws(FalloPasarela) -> ControlesCasa { try await leer(ControlesCasa.self, .houseControls) }
    func ordenCasa(_ id: String, _ cuerpo: sending [String: Any]) async throws(FalloPasarela) { try await pedir(.houseAction, id: id, cuerpo: cuerpo) }
}
