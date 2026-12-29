import FogarWire
import Foundation

/// What the people and device pages of Ajustes read from the gateway. One per page and per account
/// (the page's identity is the account), so an answer that comes late never reaches someone else's.
@Observable final class ModeloHogar {
    enum Dato: CaseIterable { case yo, personas, roles, aparatos, mios, agentes, hogar, familias, ejecucion }
    enum Carga: Equatable { case cargando, lista, fallo(String) }

    private(set) var carga = Carga.cargando
    private(set) var yo: Yo?
    private(set) var personas: [Persona] = []
    private(set) var roles = Roles()
    private(set) var aparatos: [AparatoHogar] = []
    private(set) var mios: [MiAparato] = []
    private(set) var agentes: AgentesConversacion?
    private(set) var hogar: Hogar?
    private(set) var familias: [FamiliaHogar] = []
    /// Where each agent runs. One detail more: without it, it is just not said.
    private(set) var ejecucion: [AgenteEjecuta] = []
    /// What could not be read the last time: empty is not «there is none».
    private(set) var sinLeer: [Dato: FalloPasarela] = [:]

    @ObservationIgnored let pasarela: Pasarela
    @ObservationIgnored private let esencial: [Dato]
    @ObservationIgnored private let extra: [Dato]

    /// `esencial`: without it there is no page. `extra`: what the account may not be allowed to
    /// read; the page says less, but is there.
    init(_ pasarela: Pasarela, esencial: [Dato], extra: [Dato] = []) {
        self.pasarela = pasarela
        self.esencial = esencial
        self.extra = extra
    }

    func cargar() async {
        if case .fallo = carga { carga = .cargando }
        let f = await releer(esencial)
        guard !Task.isCancelled else { return }
        // What was already on screen stays there.
        if let f, carga != .lista { carga = .fallo(Textos.motivoGente(f)); return }
        await releer(extra.filter { $0 != .ejecucion })
        if carga != .lista { carga = .lista }
        // It waits for OpenClaw, and only adds a line.
        if extra.contains(.ejecucion) { await releer([.ejecucion]) }
    }

    /// Reads those again; the first failure, or nil.
    @discardableResult
    func releer(_ datos: [Dato]) async -> FalloPasarela? {
        await withTaskGroup(of: FalloPasarela?.self) { g in
            for d in datos { g.addTask { await self.leer(d) } }
            var primero: FalloPasarela?
            for await f in g { primero = primero ?? f }
            return primero
        }
    }

    private func leer(_ d: Dato) async -> FalloPasarela? {
        do throws(FalloPasarela) {
            switch d {
            case .yo: poner(\.yo, try await pasarela.leer(Yo.self, .me))
            case .personas: poner(\.personas, try await pasarela.leer([Persona].self, .users))
            case .roles: poner(\.roles, try await pasarela.leer(Roles.self, .roles))
            case .aparatos: poner(\.aparatos, try await pasarela.leer([AparatoHogar].self, .devices))
            case .mios: poner(\.mios, try await pasarela.leer([MiAparato].self, .myDevices))
            case .agentes: poner(\.agentes, try await pasarela.leer(AgentesConversacion.self, .conversationAgents))
            case .hogar: poner(\.hogar, try await pasarela.leer(Hogar.self, .home))
            // OpenClaw being away must not leave in doubt what was just saved (`motivo`).
            case .ejecucion: poner(\.ejecucion, (try? await pasarela.leer(EjecucionAgentes.self, .orchestratorAgents))?.agents ?? [])
            case .familias: poner(\.familias, try await pasarela.leer([FamiliaHogar].self, .toolFamilies))
            }
            if sinLeer[d] != nil { sinLeer[d] = nil }
            return nil
        } catch {
            sinLeer[d] = error
            return error
        }
    }

    func sinPermiso(_ d: Dato) -> Bool { if case .rechazado(403, _) = sinLeer[d] { true } else { false } }

    private func poner<V: Equatable>(_ k: ReferenceWritableKeyPath<ModeloHogar, V>, _ v: V) {
        if self[keyPath: k] != v { self[keyPath: k] = v }
    }

    /// A write and, whatever it answered, what there is now. Never repeated by itself.
    func escribir(_ op: WireGatewayOp, id: String? = nil, sub: String? = nil, cuerpo: sending [String: Any]? = nil, releer datos: [Dato]) async -> FalloPasarela? {
        var fallo: FalloPasarela?
        do throws(FalloPasarela) { try await pasarela.pedir(op, id: id, sub: sub, cuerpo: cuerpo) } catch { fallo = error }
        await releer(datos)
        return fallo
    }

    /// The same for what takes something away: already gone is done, and without an answer the list tells.
    func quitar(_ op: WireGatewayOp, id: String, cuerpo: sending [String: Any]? = nil, releer datos: [Dato], sigue: () -> Bool) async -> String? {
        let f = await escribir(op, id: id, cuerpo: cuerpo, releer: datos)
        switch f {
        case nil, .rechazado(404, _): return nil
        case let f? where f.incierta && !sigue(): return nil
        case let f?: return motivo(f)
        }
    }

    /// The reason it failed; nil, changed. Without an answer nothing can be read to know.
    func cambiarMiContrasena(actual: String, nueva: String) async -> String? {
        guard let f = await escribir(.myPassword, cuerpo: ["current_password": actual, "new_password": nueva], releer: []) else { return nil }
        return f.quizaHecho ? "Fogar no ha contestado y no se sabe si la contraseña cambió. Repítelo: si dice que la actual no es esa y la has escrito bien, es que ya cambió." : motivo(f)
    }

    /// Why a write that is not seen done failed, once everything was read again.
    func motivo(_ f: FalloPasarela) -> String { motivo(f, leido: true) }

    /// `leido`: whether what the page reads by itself could be read.
    func motivo(_ f: FalloPasarela, leido: Bool) -> String {
        guard f.incierta else { return Textos.motivoGente(f) }
        // Not being allowed to read something is no news; any other failure leaves it unknown.
        let ciegas = sinLeer.values.contains { if case .rechazado(403, _) = $0 { false } else { true } }
        return ciegas || !leido ? "Se ha cortado y no se sabe si se ha hecho. Cuando vuelva la conexión, mira cómo ha quedado."
            : "Fogar no ha contestado y el cambio no está hecho. Prueba otra vez."
    }

    // MARK: Who may do what

    /// How I can change my password: with the current one, or as one more person of the home (an
    /// older gateway, with permission over people); nil, no way.
    enum ViaContrasena { case propia, comoPersona }
    var viaContrasena: ViaContrasena? {
        if yo?.features?.contains("own_password") == true { return .propia }
        return alcance?.tiene("people") == true ? .comoPersona : nil
    }

    var alcance: Alcance? {
        guard let yo else { return nil }
        let mia = personas.first { $0.id == yo.user.id }
        return Alcance(yo: yo.user.id, dueno: yo.user.role == "owner", permisos: Set(yo.permissions ?? []),
                       agentes: yo.user.role == "owner" ? nil : mia.map(\.allowed_agents) ?? agentes?.agents, roles: roles,
                       deMiRol: mia.flatMap { roles[$0.rol]?.permissions })
    }

    /// The home's agents that can be given: never someone's own.
    var repartibles: [String] {
        let suyos = Set(personas.compactMap { $0.own_agent?.id })
        return (agentes?.agents ?? []).filter { !suyos.contains($0) }
    }

    func aparato(_ id: String) -> AparatoHogar? { aparatos.first { $0.id == id } }

    func persona(_ id: String?) -> Persona? { personas.first { $0.id == id } }

    /// «de Marta», or «de una persona» when this account may not read who.
    func duena(_ a: AparatoHogar) -> String? { a.user_id.map { persona($0).map { "de \($0.display_name)" } ?? "de una persona" } }

    /// The owner whose device this is, when I am not one: only they change it, and the gateway refuses the rest.
    func soloSuyo(_ a: AparatoHogar) -> Persona? {
        guard let yo, yo.user.role != "owner", let p = persona(a.user_id), p.role == "owner" else { return nil }
        return p
    }

    /// Who offers a family of the home, seen from one device.
    func quienOfrece(_ f: FamiliaHogar, desde a: AparatoHogar) -> String {
        guard let id = f.device_id else { return "Ningún dispositivo la ofrece hasta que se la des a uno." }
        guard id == a.id else { return "La ofrece \(aparato(id).map { "«\($0.name)»" } ?? "otro dispositivo del hogar"). Si se la das a este, la pierde." }
        return f.assigned == true ? "La ofrece este dispositivo: se eligió a mano." : "La ofrece este dispositivo: fue el primero en ofrecerla."
    }

    /// Where the home's notices can sound: any device in use of the home or of someone who can enter.
    /// The chosen one is always there, so it is not taken for «Ninguno».
    var dondeAvisar: [(id: String, nombre: String)] {
        aparatos.filter { a in
            a.id == hogar?.notify_client_id || a.is_active && a.push_enabled != false && (a.user_id == nil || persona(a.user_id)?.is_active == true)
        }.map { a in
            let suena = a.output_mode.flatMap { $0.isEmpty ? nil : $0.contains("audio") } ?? (a.client_type != "web")
            let notas = [duena(a), suena ? nil : "solo texto, no suena", a.is_active ? nil : "desactivado"].compactMap(\.self)
            return (a.id, notas.isEmpty ? a.name : "\(a.name) (\(notas.joined(separator: ", ")))")
        }
    }

    // MARK: Device keys (they are returned, never kept)

    func rotar(_ a: AparatoHogar) async -> Result<ClaveNueva, AvisoGente> {
        do throws(FalloPasarela) {
            let c = try await pasarela.leer(ClaveNueva.self, .deviceRotateKey, id: a.id)
            await releer([.aparatos])
            return .success(c)
        } catch {
            let relectura = await releer([.aparatos])
            guard error.incierta else { return .failure(AvisoGente(Textos.motivoGente(error))) }
            if relectura != nil { return .failure(AvisoGente("Fogar no ha contestado y no se sabe si la clave cambió. Si el dispositivo deja de entrar, cámbiala otra vez.")) }
            return .failure(AvisoGente(aparato(a.id)?.key_fp == a.key_fp
                ? "Fogar no ha contestado a tiempo y la clave sigue siendo la de antes."
                : "La clave sí cambió, pero la nueva no ha llegado. Cámbiala otra vez para verla."))
        }
    }

    func crearAparato(nombre: String, tipo: String) async -> Result<ClaveNueva, AvisoGente> {
        let antes = Set(aparatos.map(\.id))
        do throws(FalloPasarela) {
            let c = try await pasarela.leer(ClaveNueva.self, .deviceCreate, cuerpo: ["name": nombre, "client_type": tipo.isEmpty ? NSNull() : tipo as Any])
            await releer([.aparatos])
            return .success(c)
        } catch {
            let relectura = await releer([.aparatos])
            if error.incierta, relectura != nil { return .failure(AvisoGente("Se ha cortado y no se sabe si se ha creado. Mira la lista antes de crearlo otra vez.")) }
            // By id, not by name: names repeat.
            if error.incierta, aparatos.contains(where: { !antes.contains($0.id) && $0.name == nombre }) {
                return .failure(AvisoGente("El dispositivo se ha creado, pero su clave no ha llegado. Ábrelo en la lista y cámbiala para verla."))
            }
            return .failure(AvisoGente(motivo(error)))
        }
    }
}

/// «Actividad de herramientas»: what the agents used of the devices, the last first, a page at a time.
@Observable final class ActividadHerramientas {
    static let pagina = 30
    private(set) var filas: [LlamadaHerramienta]?
    private(set) var hayMas = false
    private(set) var leyendo = false
    private(set) var fallo: String?
    @ObservationIgnored private let pasarela: Pasarela

    init(_ p: Pasarela) { pasarela = p }

    /// The next page: the calls before the last one there is.
    func leer() async {
        guard !leyendo else { return }
        (leyendo, fallo) = (true, nil)
        defer { leyendo = false }
        let ultima = filas?.last?.id
        do throws(FalloPasarela) {
            let mas = try await pasarela.leer([LlamadaHerramienta].self, .toolCalls, id: ultima.map(String.init))
            filas = (filas ?? []) + mas.filter { f in ultima.map { f.id < $0 } ?? true }
            hayMas = mas.count >= Self.pagina
        } catch { fallo = Textos.motivoGente(error) }
    }
}

/// A sentence for the person, as an error.
struct AvisoGente: Error, Equatable {
    let texto: String
    init(_ texto: String) { self.texto = texto }
}

/// A pairing code while its sheet is open. The code is only in memory, and dies with the sheet.
@Observable final class ModeloCodigo {
    enum Estado: Equatable {
        case abriendo, abierto, caducado, quemado, anulado
        case usado(id: String?, nombre: String)
        /// The gateway keeps a few open at once and there is no room.
        case lleno
        case fallo(String)
    }

    private(set) var estado = Estado.abriendo
    private(set) var codigo: String?
    private(set) var permisos = PermisosCodigo()
    /// By this Mac's own clock, which also runs asleep: the gateway's hour may not be the same.
    private(set) var fin = ContinuousClock.now
    private(set) var anulando = false
    /// The code's, until it is known that it no longer opens.
    @ObservationIgnored private var id: String?
    @ObservationIgnored private var vuelta = 0
    @ObservationIgnored private let pasarela: Pasarela
    /// The gateway gives ten minutes; five seconds are for the answer's way here.
    @ObservationIgnored private let dura: Duration
    @ObservationIgnored private let ritmo: Duration

    init(_ pasarela: Pasarela, dura: Duration = .seconds(595), ritmo: Duration = .seconds(2)) {
        self.pasarela = pasarela
        self.dura = dura
        self.ritmo = ritmo
    }

    func quedan(_ ahora: ContinuousClock.Instant = .now) -> Int { max(0, Int(ahora.duration(to: fin).components.seconds)) }

    /// What a code gives is fixed when it opens: another choice is another code.
    func cambiar(_ p: PermisosCodigo) async {
        permisos = p
        await abrir()
    }

    func abrir() async {
        vuelta += 1
        let mia = vuelta
        anulando = false
        (codigo, estado) = (nil, .abriendo)
        if let anterior = id {
            let otro = await anular(anterior)
            guard mia == vuelta else { return }
            if otro != Self.sigueAbierto { id = nil }
            if let otro { estado = otro; return }
        }
        do throws(FalloPasarela) {
            let e = try await pasarela.leer(Emparejamiento.self, .pairingOpen, cuerpo: permisos.plantilla)
            // Closed, or changed, while it was opening: nobody has seen this code, nor will.
            guard mia == vuelta else { _ = await anular(e.id); return }
            (id, codigo, fin, estado) = (e.id, e.code, .now + dura, .abierto)
        } catch {
            guard mia == vuelta else { return }
            if case .rechazado(409, _) = error { estado = .lleno } else { estado = .fallo(Textos.motivoGente(error)) }
        }
    }

    /// The sheet closes: the code must not outlive it.
    func cerrar() async {
        vuelta += 1
        let mia = vuelta
        guard let abierto = id else {
            if estado == .abriendo { estado = .anulado }
            return
        }
        (codigo, estado, anulando) = (nil, .abriendo, true)
        let otro = await anular(abierto)
        guard mia == vuelta else { return } // asked again meanwhile: that one says how it ended
        if otro != Self.sigueAbierto { id = nil }
        (estado, anulando) = (otro ?? .anulado, false)
    }

    /// A code nobody could confirm as cancelled is never said to be: it still lets a device in.
    private static let sigueAbierto = Estado.fallo("No se ha podido confirmar que el código esté anulado: puede valer hasta que caduque, a los diez minutos. Prueba otra vez.")

    /// Cancels it. Nil, it no longer opens; if not, what there is to say: someone had used it, or it may still be open.
    private func anular(_ id: String) async -> Estado? {
        do throws(FalloPasarela) { try await pasarela.pedir(.pairingCancel, id: id) } catch {
            do throws(FalloPasarela) {
                let e = try await pasarela.leer(Emparejamiento.self, .pairing, id: id)
                if e.state == "used" { return .usado(id: e.client_id, nombre: e.client_name ?? "El dispositivo") }
                return e.state == "open" ? Self.sigueAbierto : nil
            } catch {
                if case .rechazado(404, _) = error { return nil }
                return Self.sigueAbierto
            }
        }
        return nil
    }

    func anularAbiertos() async {
        estado = .abriendo
        do throws(FalloPasarela) {
            for a in try await pasarela.leer([Emparejamiento].self, .pairings) where a.state == "open" {
                if await anular(a.id) == Self.sigueAbierto { estado = Self.sigueAbierto; return }
            }
        } catch { estado = .fallo(Textos.motivoGente(error)); return }
        await abrir()
    }

    /// Looks whether a device used it, only while the sheet is on screen.
    func vigilar() async {
        while !Task.isCancelled, estado == .abierto || estado == .abriendo {
            try? await Task.sleep(for: ritmo)
            guard !Task.isCancelled, estado == .abierto, let id else { continue }
            let e = try? await pasarela.leer(Emparejamiento.self, .pairing, id: id)
            guard !Task.isCancelled, estado == .abierto, self.id == id else { continue }
            let nuevo: Estado? = switch e?.state {
            case "used": .usado(id: e?.client_id, nombre: e?.client_name ?? "El dispositivo")
            case "expired": .caducado
            case "cancelled": e?.burned == true ? .quemado : .anulado
            default: quedan() == 0 ? .caducado : nil
            }
            if let nuevo { (self.id, codigo, estado) = (nil, nil, nuevo) }
        }
    }
}
