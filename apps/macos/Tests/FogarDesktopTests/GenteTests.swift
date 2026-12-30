import Foundation
import Testing
@testable import FogarDesktop

private func leer<T: Decodable>(_ t: T.Type, _ json: String) throws -> T { try JSONDecoder().decode(t, from: Data(json.utf8)) }

private func persona(_ id: String, _ rol: String = "member", propio: String? = nil, agentes: String = "null", suyo: String = "null") throws -> Persona {
    try leer(Persona.self, """
    {"id":"\(id)","username":"\(id)","display_name":"\(id)","role":"\(rol)","role_id":\(propio.map { "\"\($0)\"" } ?? "null"),
     "agent":null,"allowed_agents":\(agentes),"is_active":true,"own_agent":\(suyo),"algo_nuevo":1}
    """)
}

private func json(_ c: [String: Any]) -> String {
    (try? JSONSerialization.data(withJSONObject: c, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) } ?? ""
}

@Suite struct GenteTests {
    let roles = Roles(
        permissions: [("house.view", nil), ("house.control", "house.view"), ("house.open", "house.control"), ("chat", nil), ("people", nil), ("roles", "people")]
            .map { PermisoRol(id: $0.0, group: $0.0.hasPrefix("house") ? "Casa" : "Otros", label: $0.0, hint: nil, requires: $0.1) },
        roles: [
            Rol(id: "owner", name: "Dueño", builtin: true, adjusted: false, permissions: ["house.view", "house.control", "house.open", "chat", "people", "roles"]),
            Rol(id: "admin", name: "Administrador", builtin: true, adjusted: false, permissions: ["house.view", "house.control", "chat", "people", "roles"]),
            Rol(id: "member", name: "Miembro", builtin: true, adjusted: false, permissions: ["house.view", "chat"]),
            Rol(id: "r-1", name: "Portero", builtin: false, adjusted: false, permissions: ["house.view", "house.control", "house.open"]),
        ])

    func alcance(_ rol: String, agentes: [String]? = nil, sin: String? = nil) -> Alcance {
        Alcance(yo: "yo", dueno: rol == "owner", permisos: Set(roles[rol]!.permissions.filter { $0 != sin }), agentes: agentes, roles: roles)
    }

    @Test func quienTocaAQuien() throws {
        let admin = alcance("admin"), dueno = alcance("owner")
        #expect(try dueno.toca(persona("a", "owner")) && !admin.toca(persona("a", "owner")))
        // Someone whose role does more than I do.
        #expect(try !admin.toca(persona("b", propio: "r-1")) && dueno.toca(persona("b", propio: "r-1")))
        #expect(try admin.toca(persona("c", "admin")) && !admin.quita(persona("c", "admin")))
        #expect(try !dueno.quita(persona("yo", "owner")))
        // Someone with an agent I do not have; their own one does not count.
        let limitado = alcance("admin", agentes: ["main"])
        #expect(try limitado.toca(persona("d", agentes: #"["main"]"#)) && !limitado.toca(persona("d", agentes: #"["otro"]"#)))
        #expect(try !limitado.toca(persona("d")))
        #expect(try limitado.toca(persona("d", agentes: #"["d"]"#, suyo: #"{"id":"d","state":"ready"}"#)))
    }

    /// The one rule for dragging, the menu, their page and the role's.
    @Test func aQueRolesPuedeIrCadaUno() throws {
        let dueno = alcance("owner"), admin = alcance("admin")
        #expect(try dueno.destinos(persona("a")).map(\.id) == ["owner", "admin", "r-1"])
        #expect(try dueno.destinos(persona("a", "owner")).map(\.id) == ["admin", "member", "r-1"])
        // My own role, never: so there is always an owner left.
        #expect(try dueno.destinos(persona("yo", "owner")).isEmpty)
        // An agent of their own cannot go with being an owner.
        #expect(try dueno.destinos(persona("d", agentes: #"["d"]"#, suyo: #"{"id":"d","state":"ready"}"#)).map(\.id) == ["admin", "r-1"])
        #expect(try admin.destinos(persona("a")).map(\.id) == ["admin"])
        #expect(try admin.destinos(persona("c", "admin")).isEmpty && admin.destinos(persona("b", propio: "r-1")).isEmpty)
        #expect(try alcance("admin", sin: "roles").destinos(persona("a")).isEmpty && alcance("admin", sin: "people").destinos(persona("a")).isEmpty)
    }

    @Test func nadieDesapareceDeLaLista() throws {
        let g = try roles.conGente([persona("a", "owner"), persona("b"), persona("c", propio: "r-borrado")])
        #expect(g.map(\.rol.id) == ["owner", "admin", "member", "r-1"] && g.map { $0.gente.map(\.id) } == [["a"], [], ["b", "c"], []])
    }

    @Test func unRolNuevoParteDeOtroConLoQueSePuedeDar() {
        #expect(roles.partir(de: "r-1", alcance("owner")) == ["house.view", "house.control", "house.open"])
        #expect(roles.partir(de: "r-1", alcance("admin")) == ["house.view", "house.control"])
    }

    /// Who has to choose agents first goes to their page with the role proposed; the rest, just asked.
    @Test func moverPreguntaOAbreLaFicha() throws {
        #expect(try EleccionPersonas.paso(de: persona("a", agentes: #"["main"]"#), a: "admin", roles) == .mover(.init(persona: "a", rol: "admin")))
        #expect(try EleccionPersonas.paso(de: persona("a", "owner"), a: "member", roles) == .abrir(.persona("a", rol: "member")))
        #expect(try EleccionPersonas.paso(de: persona("a", propio: "r-1", agentes: "[]"), a: "member", roles) == .abrir(.persona("a", rol: "member")))
        #expect(try EleccionPersonas.paso(de: persona("d", agentes: "[]", suyo: #"{"id":"d","state":"ready"}"#), a: "member", roles) == .mover(.init(persona: "d", rol: "member")))
    }

    /// The gateway wants the agents of who stops being an owner, also when the role does not talk and nobody chose them.
    @Test func moverDiceLosAgentesDeQuienEraDueno() throws {
        #expect(try EleccionPersonas.paso(de: persona("a", "owner"), a: "r-1", roles) == .mover(.init(persona: "a", rol: "r-1")))
        #expect(try json(BorradorPersona.mover(persona("a", "owner"), a: "r-1", roles)) == #"{"allowed_agents":[],"role":"member","role_id":"r-1"}"#)
        #expect(try json(BorradorPersona.mover(persona("a", agentes: #"["main"]"#), a: "admin", roles)) == #"{"role":"admin","role_id":null}"#)
        #expect(try json(BorradorPersona.mover(persona("a", agentes: #"["main"]"#), a: "owner", roles)) == #"{"allowed_agents":null,"role":"owner","role_id":null}"#)
    }

    /// Discarded to do something else, the page does not come back with the role it proposed, nor with the copy.
    @Test func loDescartadoNoVuelve() {
        let m = EleccionPersonas.Movimiento(persona: "a", rol: "r-1"), e = EleccionPersonas()
        for (abierto, queda) in [(EleccionPersonas.Sitio.persona("b", rol: "member"), EleccionPersonas.Sitio.persona("b")), (.rolNuevo(copiaDe: "r-1"), .rolNuevo(copiaDe: nil))] {
            e.pedir(.abrir(abierto))
            e.sucio = true
            e.pedir(.mover(m))
            e.descartar()
            #expect(e.sitio == queda && e.mueve == m)
        }
    }

    /// «Guardar» in the question with the page busy: it fails and says so, and the next one works.
    @Test func guardarConOtraCosaEnMarchaNoSeAtasca() {
        let e = EleccionPersonas()
        e.sucio = true
        e.pedir(.abrir(.nueva))
        e.guardarAntes()
        #expect(e.ocupada(e.vez).hasPrefix("Espera") && !e.guarda && e.sitio == nil)
        e.guardarAntes()
        e.acaba(e.vez)
        #expect(e.sitio == .nueva)
    }

    @Test func soloVaLoQueTraeAEsaPersona() async {
        var vino: [String] = []
        for texto in ["otra cosa", "Ana"] {
            EleccionPersonas.trae([NSItemProvider(object: texto as NSString)], a: "Ana") { vino.append(texto) }
        }
        for _ in 0..<100 where vino.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(vino == ["Ana"])
    }

    /// A session from before a permission existed cannot use it, but its role gives it.
    @Test func loQueSeDaEsLoDelRolNoLoDeLaSesion() {
        let p = roles.permissions[2] // house.open
        #expect(alcance("owner", sin: "house.open").bloqueo(p, con: ["house.view", "house.control"]) == nil)
        #expect(roles.partir(de: "r-1", alcance("owner", sin: "house.open")).contains("house.open"))
        var a = alcance("admin", sin: "house.control")
        #expect(!a.puedeDar("house.control") && !a.daRoles.contains { $0.id == "admin" })
        a.deMiRol = roles["admin"]?.permissions
        #expect(a.puedeDar("house.control") && !a.tiene("house.control") && !a.puedeDar("house.open") && a.daRoles.contains { $0.id == "admin" })
    }

    @Test func conCambiosSinGuardarMoverEspera() {
        let m = EleccionPersonas.Movimiento(persona: "a", rol: "r-1")
        let e = EleccionPersonas()
        e.pedir(.abrir(.persona("b")))
        e.pedir(.mover(m))
        #expect(e.mueve == m && e.vez == 1) // nothing to lose: the open page stays as it is
        e.mueve = nil
        e.sucio = true
        e.pedir(.mover(m))
        #expect(e.pregunta && e.mueve == nil && e.sitio == .persona("b"))
        // «Guardar», and it fails: nothing moves, and saving later by hand does not move it either.
        e.guardarAntes()
        e.falla(e.vez)
        e.acaba(e.vez)
        #expect(e.mueve == nil)
        // It goes well: then it is asked.
        e.guardarAntes()
        e.acaba(e.vez)
        #expect(e.mueve == m && !e.guarda)
        // Discarded: the page starts again without what it had.
        (e.mueve, e.sucio) = (nil, true)
        let antes = e.vez
        e.pedir(.mover(m))
        e.descartar()
        #expect(e.mueve == m && !e.sucio && e.vez == antes + 1 && e.sitio == .persona("b"))
    }

    @Test func loQueAcabaTardeNoMueveOtraFicha() {
        let e = EleccionPersonas()
        e.pedir(.abrir(.rol("r-1")))
        let turno = e.vez
        e.pedir(.abrir(.persona("b")))
        e.acaba(turno, abre: .abrir(nil))
        #expect(e.sitio == .persona("b"))
        // Typed while it was being saved: it stays, though leaving had been asked.
        e.sucio = true
        e.pedir(.abrir(.nueva))
        e.guardarAntes()
        e.acaba(e.vez, limpio: false)
        #expect(e.sitio == .persona("b") && e.sucio && !e.guarda)
    }

    @Test func rolesQueSeDanYSeEditan() {
        #expect(alcance("owner").daRoles.map(\.id) == ["owner", "admin", "member", "r-1"])
        #expect(alcance("admin").daRoles.map(\.id) == ["admin", "member"])
        #expect(alcance("admin", sin: "roles").daRoles.map(\.id) == ["member"])
        #expect(!alcance("owner").edita(roles["owner"]!, mio: "owner") && alcance("owner").edita(roles["admin"]!, mio: "owner"))
        #expect(!alcance("admin").edita(roles["admin"]!, mio: "r-9") && !alcance("admin").edita(roles["member"]!, mio: "member"))
        #expect(alcance("admin").bloqueo(roles.permissions[2], con: ["house.view", "house.control"]) == "Tú no lo tienes: no lo puedes dar")
        #expect(alcance("owner").bloqueo(roles.permissions[2], con: ["house.view"]) == "Necesita «house.control»")
    }

    @Test func quitarUnPermisoArrastraLosQueLoNecesitan() {
        #expect(roles.alternar(["house.view", "house.control", "house.open", "chat"], "house.view", false) == ["chat"])
        #expect(roles.alternar(["chat"], "house.view", true) == ["house.view", "chat"])
        #expect(roles.diferencia(["house.view", "chat"], ["house.view", "people"]) == "Gana: people.\nPierde: chat.")
        #expect(roles.diferencia(["chat"], ["chat"]) == "Puede lo mismo que ahora.")
    }

    @Test func soloSeMandaLoCambiado() throws {
        let base = BorradorPersona(try persona("leo", agentes: #"["main"]"#))
        var b = base
        #expect(b.cambios(desde: base, roles).isEmpty)
        b.nombre = " Leo "
        #expect(json(b.cambios(desde: base, roles)) == #"{"display_name":"Leo"}"#)
        b.pasar(a: "r-1", base: base)
        #expect(json(b.cambios(desde: base, roles)) == #"{"display_name":"Leo","role":"member","role_id":"r-1"}"#)
        b = base
        b.marcar("estudio", true, orden: ["main", "estudio"])
        #expect(json(b.cambios(desde: base, roles)) == #"{"agent":"main","allowed_agents":["main","estudio"]}"#)
        b.agentes = .todos
        b.atiende = nil
        #expect(json(b.cambios(desde: base, roles)) == #"{"allowed_agents":null}"#)
    }

    @Test func quienDejaDeSerDuenoEligeAgentes() throws {
        let base = BorradorPersona(try persona("ana", "owner"))
        var b = base
        b.pasar(a: "member", base: base)
        #expect(b.faltanAgentes(roles, base: base) == "Elige qué agentes puede usar")
        // Never «all» without having been chosen.
        #expect(b.cambios(desde: base, roles)["allowed_agents"] as? [String] == [])
        b.pasar(a: "owner", base: base)
        #expect(b == base)
    }

    @Test func altaConAgentesOConUnoPropio() {
        var b = BorradorPersona()
        b.nombre = "Nora"
        #expect(b.faltanAgentes(roles, base: nil) != nil)
        b.agentes = .propio
        #expect(json(b.alta(usuario: "nora", nombreAgente: "nora", modelo: nil, roles))
            == #"{"display_name":"Nora","own_agent":{"id":"nora"},"role":"member","role_id":null,"username":"nora"}"#)
        b.agentes = .solo(["main"])
        #expect(json(b.alta(usuario: "nora", nombreAgente: "", modelo: nil, roles))
            == #"{"agent":"main","allowed_agents":["main"],"display_name":"Nora","role":"member","role_id":null,"username":"nora"}"#)
        #expect(BorradorPersona.usuarioVale("nora.b-1") && !BorradorPersona.usuarioVale("nora b") && !BorradorPersona.usuarioVale("-nora"))
        #expect(!BorradorPersona.claveVale("1234567") && BorradorPersona.claveVale("12345678"))
        #expect(BorradorPersona.claveVale(String(repeating: "ñ", count: 512)) && !BorradorPersona.claveVale(String(repeating: "ñ", count: 513)))
    }

    /// Another person changed it meanwhile: theirs stays, mine too, and only mine is sent.
    @Test func loDeOtroNoSePisa() throws {
        let vieja = BorradorPersona(try persona("leo", agentes: #"["main"]"#))
        var mia = vieja
        mia.nombre = "Leo B"
        let nueva = BorradorPersona(try persona("leo", "admin", agentes: #"["main","estudio"]"#))
        let r = mia.sobre(nueva, desde: vieja)
        #expect(r.nombre == "Leo B" && r.rol == "admin")
        #expect(json(r.cambios(desde: nueva, roles)) == #"{"display_name":"Leo B"}"#)

        let antes = BorradorRol(nombre: "Portero", permisos: ["house.view", "house.control"])
        let mio = BorradorRol(nombre: "Portero", permisos: ["house.view", "house.control", "house.open"])
        let ahora = BorradorRol(nombre: "Puerta", permisos: ["house.view", "house.control", "chat"])
        #expect(mio.sobre(ahora, desde: antes, roles) == BorradorRol(nombre: "Puerta", permisos: ["house.view", "house.control", "house.open", "chat"]))
    }

    /// These come as a 403 or a 409, but the reason is not the account's permissions.
    @Test func frasesDelGateway() {
        #expect(Textos.motivoGente(.rechazado(409, codigo: "last_owner")).contains("último dueño"))
        #expect(Textos.motivoGente(.rechazado(403, codigo: "own_role")) == "Tu propio rol lo cambia otra persona.")
        #expect(Textos.motivoGente(.rechazado(403, codigo: "others_credential")).contains("solo las cambia ella"))
        #expect(Textos.motivoGente(.rechazado(403, codigo: "missing_scope")) == FalloPasarela.rechazado(403, codigo: nil).texto)
        #expect(Textos.motivoGente(.sinConexion) == FalloPasarela.sinConexion.texto)
    }
}
