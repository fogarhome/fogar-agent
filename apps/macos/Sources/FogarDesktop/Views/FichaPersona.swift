import FogarWire
import SwiftUI

/// The page beside the list of Personas: a narrow column that scrolls by itself.
struct Ficha<Contenido: View>: View {
    static var margen: CGFloat { 20 }
    let titulo: String
    let notas: [String]
    @ViewBuilder let contenido: Contenido

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(titulo).titularFogar(24).lineLimit(4).fixedSize(horizontal: false, vertical: true).padding(.bottom, 2)
                    ForEach(notas, id: \.self) { Text($0).meta().fixedSize(horizontal: false, vertical: true) }
                }
                .padding(.horizontal, 16)
                contenido
            }
            .frame(maxWidth: 720, alignment: .leading)
            .padding(.horizontal, Self.margen).padding(.top, 12).padding(.bottom, 32)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .environment(\.formaApilada, true)
    }
}

extension View {
    /// The page tells what it has unsaved, and saves when the question about leaving it says so.
    func enlazada(_ e: EleccionPersonas, sucio: Bool, puede: Bool, guardar: @escaping () -> Void) -> some View {
        onChange(of: [sucio, puede], initial: true) { (e.sucio, e.puede) = (sucio, puede) }
            .onChange(of: e.guarda) { _, si in if si { guardar() } }
            .declaraSinGuardar(sucio)
    }
}

/// Everything there is to give and what this role has of it. Only to look at: the role gives it.
private struct PermisosDelRol: View {
    let roles: Roles
    let rol: String

    var body: some View {
        let suyos = Set(roles[rol]?.permissions ?? [])
        Separador()
        VStack(alignment: .leading, spacing: 14) {
            if suyos.isEmpty { Text("Solo puede entrar y ver su cuenta.").meta() } else if suyos.count == roles.permissions.count { Text("Puede hacerlo todo.").meta() }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 20, alignment: .topLeading)], alignment: .leading, spacing: 14) {
                ForEach(roles.grupos, id: \.nombre) { g in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(g.nombre).font(Tipo.texto(13, peso: 600)).foregroundStyle(Color.huesoSuave).accessibilityAddTraits(.isHeader)
                        ForEach(g.permisos) { p in
                            let si = suyos.contains(p.id)
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: si ? "checkmark" : "minus").font(.system(size: 11, weight: .bold)).frame(width: 14)
                                Text(p.label).font(Tipo.texto(14, peso: si ? 500 : 400)).fixedSize(horizontal: false, vertical: true)
                            }
                            .foregroundStyle(si ? Color.hueso : .huesoTenue)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(p.label).accessibilityValue(si ? "Sí" : "No")
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Which agents someone may use: all, some, or (someone new) one of their own.
private struct EditorAgentes<Propio: View>: View {
    let modelo: ModeloHogar
    let alcance: Alcance
    @Binding var borrador: BorradorPersona
    var nueva = false
    var error: String?
    /// What is asked about the one of their own.
    @ViewBuilder var propio: Propio

    private enum Modo: Hashable { case todos, solo, propio }

    var body: some View {
        // What they already have stays on the list, even if this account cannot give it.
        let lista = modelo.repartibles + actuales.filter { !modelo.repartibles.contains($0) }
        Grupo(titulo: "Agentes que puede usar") { VStack(alignment: .leading, spacing: 8) {
            Segmentado(titulo: "Agentes que puede usar",
                       opciones: (nueva ? [(Modo.propio, "Uno propio")] : []) + (alcance.agentes == nil ? [(.todos, "Todos")] : []) + [(.solo, "Solo estos")],
                       elegida: modo) { m in
                switch m {
                case .todos: (borrador.agentes, borrador.atiende) = (.todos, nil)
                case .propio: (borrador.agentes, borrador.atiende) = (.propio, nil)
                case .solo: if modo != .solo { (borrador.agentes, borrador.atiende) = (.solo([]), nil) }
                }
            }
            .padding(.horizontal, 16)
            if modo == .solo {
                VStack(spacing: 0) {
                    if lista.isEmpty {
                        if modelo.sinLeer[.agentes] != nil { Reintento(texto: "No se han podido leer los agentes.") { await modelo.releer([.agentes]) }.modifier(EnFila()) } else {
                            Text("No hay agentes que puedas dar.").meta().modifier(EnFila())
                        }
                    }
                    ForEach(lista, id: \.self) { a in
                        Casilla(titulo: a, marcada: actuales.contains(a)) { borrador.marcar(a, $0, orden: lista) }
                    }
                }
                if actuales.count > 1 {
                    FilaForma(titulo: "La atiende") {
                        SelectorPildora(titulo: "La atiende", opciones: actuales.map { ($0, $0) }, elegida: borrador.atiende) { borrador.atiende = $0 }
                    }
                }
            }
            if modo == .propio { propio }
            if let error { FraseFallo(texto: error).padding(.horizontal, 16) }
        }
        .padding(.vertical, 12).frame(maxWidth: .infinity, alignment: .leading) }
    }

    private var actuales: [String] { if case .solo(let a) = borrador.agentes { a } else { [] } }
    private var modo: Modo? {
        switch borrador.agentes {
        case .sinElegir: nil
        case .todos: .todos
        case .solo: .solo
        case .propio: .propio
        }
    }
}

// MARK: Someone new

struct PersonaNueva: View {
    let modelo: ModeloHogar
    let eleccion: EleccionPersonas
    let turno: Int
    @State private var b = Self.vacio
    /// One of their own is what is best for someone new: nobody else's memory, and closed.
    private static let vacio: BorradorPersona = {
        var b = BorradorPersona()
        b.agentes = .propio
        return b
    }()
    @State private var usuario = ""
    @State private var clave = ""
    @State private var nombreAgente = ""
    @State private var modeloAgente = ""
    @State private var modelos: ModelosAgente?
    @State private var intentado = false
    @State private var guardando = false
    @State private var fallo: String?

    var body: some View {
        let e = errores
        let vale = [e.nombre, e.usuario, e.clave, e.agentes].allSatisfy { $0 == nil }
        Ficha(titulo: "Añadir una persona", notas: ["Entrará con este usuario y esta contraseña."]) {
            Grupo {
                VStack(spacing: 0) {
                    CampoForma(titulo: "Nombre", texto: $b.nombre, error: intentado ? e.nombre : nil)
                    CampoForma(titulo: "Usuario para entrar", texto: $usuario, error: intentado ? e.usuario : nil)
                    CampoForma(titulo: "Contraseña", texto: $clave, pista: "8 caracteres o más.", error: intentado ? e.clave : nil, secreto: true)
                }
                .padding(.vertical, 6)
            }
            if let a = modelo.alcance {
                Grupo(titulo: "Qué puede hacer") {
                    FilaForma(titulo: "Rol") {
                        SelectorPildora(titulo: "Rol", opciones: a.daRoles.map { ($0.id, $0.name) }, elegida: b.rol) { b.pasar(a: $0, base: nil) }
                    }
                    .padding(.vertical, 6)
                    PermisosDelRol(roles: modelo.roles, rol: b.rol)
                }
                if b.rol != "owner", modelo.roles[b.rol]?.permissions.contains("chat") == true {
                    EditorAgentes(modelo: modelo, alcance: a, borrador: $b, nueva: true, error: intentado ? e.agentes : nil) { propio }
                }
            }
        }
        .barraGuardar(true, boton: "Añadir", guardando: guardando, fallo: fallo,
                      aviso: vale ? "\(b.nombreLimpio) entrará como «\(modelo.roles[b.rol]?.name ?? "")». Dile la contraseña en persona." : nil,
                      margen: Ficha<EmptyView>.margen, guardar: anadir, descartar: { eleccion.pedir(.abrir(nil)) })
        .enlazada(eleccion, sucio: !vacia, puede: vale, guardar: anadir)
        .onDisappear { clave = "" }
    }

    private var vacia: Bool { b == Self.vacio && usuario.isEmpty && clave.isEmpty }

    @ViewBuilder private var propio: some View {
        Text("Fogar le crea un agente solo para ella en OpenClaw, sin acceso al ordenador donde está.").meta()
            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 16).padding(.bottom, 4)
        CampoForma(titulo: "Nombre del agente", texto: $nombreAgente, pista: "Si lo dejas vacío, el de su usuario.")
        FilaForma(titulo: "Modelo") {
            SelectorPildora(titulo: "Modelo", opciones: [("", modelos?.default.map { "El de siempre (\($0))" } ?? "El de siempre")] + (modelos?.models ?? []).map { ($0, $0) },
                     elegida: modeloAgente) { modeloAgente = $0 }
        }
        .task { modelos = try? await modelo.pasarela.leer(ModelosAgente.self, .agentModels) }
    }

    private var errores: (nombre: String?, usuario: String?, clave: String?, agentes: String?) {
        let repetido = modelo.personas.contains { $0.username.caseInsensitiveCompare(usuario) == .orderedSame }
        return (
            b.nombreLimpio.isEmpty ? "Pon un nombre" : b.nombreLimpio.count > 200 ? "Es demasiado largo" : nil,
            usuario.isEmpty ? "Pon un usuario" : usuario.contains(" ") ? "Sin espacios"
                : !BorradorPersona.usuarioVale(usuario) ? "Solo letras sin acento, números, puntos y guiones" : repetido ? "Ya hay alguien que entra como «\(usuario)»" : nil,
            BorradorPersona.claveVale(clave) ? nil : "Hacen falta 8 caracteres",
            b.faltanAgentes(modelo.roles, base: nil)
        )
    }

    private func anadir() {
        intentado = true
        let e = errores
        guard !guardando else { return }
        guard [e.nombre, e.usuario, e.clave, e.agentes].allSatisfy({ $0 == nil }) else { eleccion.falla(turno); return }
        (guardando, fallo) = (true, nil)
        var cuerpo = b.alta(usuario: usuario, nombreAgente: nombreAgente.trimmingCharacters(in: .whitespaces),
                            modelo: modeloAgente.isEmpty ? nil : modeloAgente, modelo.roles)
        cuerpo["password"] = clave
        let quien = usuario
        Task { [cuerpo] in
            let f = await modelo.escribir(.userCreate, cuerpo: cuerpo, releer: [.personas, .roles])
            guardando = false
            // Not there before (checked above): without an answer, being on the list is being added.
            if f == nil || f?.incierta == true, let p = modelo.personas.first(where: { $0.username.caseInsensitiveCompare(quien) == .orderedSame }) {
                clave = ""
                AccessibilityNotification.Announcement("\(p.display_name) ya puede entrar").post()
                eleccion.acaba(turno, abre: .abrir(.persona(p.id)))
            } else {
                fallo = f.map(modelo.motivo) ?? "Se ha añadido, pero la lista no se ha podido leer. Vuelve a abrir Personas."
                eleccion.falla(turno)
            }
        }
    }
}

// MARK: One person

struct FichaPersona: View {
    let modelo: ModeloHogar
    let persona: Persona
    let alcance: Alcance
    let eleccion: EleccionPersonas
    let turno: Int
    @State private var base: BorradorPersona
    @State private var b: BorradorPersona
    @State private var guardando = false
    /// Of what is under way, the save: that one ends by itself with what waits.
    @State private var enviando = false
    @State private var fallo: String?
    /// What failed apart from the form, in the group where it was pressed.
    private enum Donde { case agente, aparatos, cuenta }
    @State private var falloAparte: (en: Donde, texto: String)?
    @State private var desactiva = false
    @State private var cambiaClave = false
    @State private var borra = false
    @State private var retira: AparatoHogar?
    @State private var claveCambiada = false

    /// `rol`: the one it opens with, proposed and not saved.
    init(modelo: ModeloHogar, persona: Persona, rol: String? = nil, alcance: Alcance, eleccion: EleccionPersonas) {
        (self.modelo, self.persona, self.alcance, self.eleccion, turno) = (modelo, persona, alcance, eleccion, eleccion.vez)
        let base = BorradorPersona(persona)
        var b = base
        if let rol { b.pasar(a: rol, base: base) }
        _base = State(initialValue: base)
        _b = State(initialValue: b)
    }

    private var yo: Bool { persona.id == alcance.yo }
    private var cambios: [String: Any] { b.cambios(desde: base, modelo.roles) }
    private var errorNombre: String? { b.nombreLimpio.isEmpty ? "Pon un nombre" : b.nombreLimpio.count > 200 ? "Es demasiado largo" : nil }
    private var errorAgentes: String? { persona.own_agent == nil ? b.faltanAgentes(modelo.roles, base: base) : nil }
    private var puedeGuardar: Bool { errorNombre == nil && errorAgentes == nil }

    var body: some View {
        let toca = alcance.toca(persona) && alcance.tiene("people")
        Ficha(titulo: persona.display_name, notas: notas) {
            Grupo(titulo: "Qué puede hacer") {
                rol(toca)
                PermisosDelRol(roles: modelo.roles, rol: b.rol)
            }
            if let suyo = persona.own_agent { agentePropio(suyo, toca) } else if toca, !yo, b.rol != "owner", modelo.roles[b.rol]?.permissions.contains("chat") == true {
                EditorAgentes(modelo: modelo, alcance: alcance, borrador: $b, error: cambios.isEmpty ? nil : errorAgentes) { EmptyView() }
            }
            if toca { Grupo { CampoForma(titulo: "Nombre", texto: $b.nombre, error: errorNombre).padding(.vertical, 6) } }
            aparatos
            if toca { cuenta }
        }
        .barraGuardar(!cambios.isEmpty, puede: puedeGuardar, guardando: guardando, fallo: fallo, aviso: aviso, margen: Ficha<EmptyView>.margen,
                      guardar: guardar, descartar: { (b, fallo) = (base, nil) })
        // What the gateway has now, with my unsaved changes on top.
        .onChange(of: persona) { _, p in
            let nueva = BorradorPersona(p)
            (b, base) = (b.sobre(nueva, desde: base), nueva)
        }
        .enlazada(eleccion, sucio: !cambios.isEmpty, puede: puedeGuardar, guardar: guardar)
        .sheet(isPresented: $cambiaClave) {
            HojaContrasena(modelo: modelo, id: persona.id, titulo: "Contraseña nueva para \(persona.display_name)",
                           texto: "Los dispositivos donde ya entró siguen dentro.") { claveCambiada = $0 }
        }
        .confirmationDialog("¿Quitarle el acceso a \(persona.display_name)?", isPresented: $desactiva) {
            Button("Quitar el acceso", role: .destructive) { hacer(.userUpdate, activa: false) }
            Button("Cancelar", role: .cancel) {}
        } message: { Text("Sus dispositivos se desconectan ya y no podrá entrar hasta que se lo devuelvas. No se borra nada.") }
        .confirmationDialog("¿Borrar a \(persona.display_name)?", isPresented: $borra) {
            Button("Borrar", role: .destructive, action: borrar)
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("Se van su cuenta, sus dispositivos y sus conversaciones privadas\(persona.own_agent == nil ? "" : ", y su agente propio"). No se puede deshacer.")
        }
        .confirmationDialog("¿Quitar «\(retira?.name ?? "")»?", isPresented: Binding(get: { retira != nil }, set: { if !$0 { retira = nil } }), presenting: retira) { a in
            Button("Quitar", role: .destructive) { quitar(a) }
            Button("Cancelar", role: .cancel) {}
        } message: { _ in Text(Textos.quitarDispositivo) }
    }

    private var notas: [String] {
        var quien = ["Entra como «\(persona.username)»"]
        if let a = persona.effective_agent { quien.append("la atiende «\(a)»\(persona.agent_shared == true ? ", compartido" : "")") }
        if !persona.is_active { quien.append("Desactivada, no puede entrar") }
        let donde = modelo.ejecucion.first { $0.agent == persona.effective_agent }
        return [quien.joined(separator: " · ")] + (donde.map { ["Dónde ejecuta «\($0.agent)»: \(Textos.ejecuta($0).lowercased())"] } ?? [])
    }

    /// What saving changes, when it is what they can do.
    private var aviso: String? {
        guard b.rol != base.rol else { return nil }
        return "\(persona.display_name) pasa a «\(modelo.roles[b.rol]?.name ?? "")».\n"
            + modelo.roles.diferencia(modelo.roles[base.rol]?.permissions ?? [], modelo.roles[b.rol]?.permissions ?? [])
    }

    private func rol(_ toca: Bool) -> some View {
        let nombre = modelo.roles[b.rol]?.name ?? "Un rol que ya no existe"
        let destinos = alcance.destinos(persona)
        let pista = yo ? "Tu propio rol y tus agentes los cambia otra persona."
            : !toca ? "Puede más que tú: solo la cambia un dueño o alguien que pueda lo mismo."
            : destinos.isEmpty ? "Su rol lo cambia quien pueda asignar roles." : nil
        return FilaForma(titulo: "Rol", pista: pista) {
            HStack(spacing: 14) {
                if destinos.isEmpty { Text(nombre).font(Tipo.texto(15, peso: 600)).foregroundStyle(Color.hueso) } else {
                    let actual = modelo.roles.roles.filter { $0.id == base.rol }
                    SelectorPildora(titulo: "Rol", opciones: (actual + destinos).map { ($0.id, $0.name) }, vacio: nombre, elegida: b.rol) { b.pasar(a: $0, base: base) }
                }
                if modelo.roles[b.rol] != nil {
                    Button("Ver este rol") { eleccion.pedir(.abrir(.rol(b.rol))) }.buttonStyle(EnlaceBoton()).font(Tipo.texto(13, peso: 550))
                }
            }
        }
        .padding(.vertical, 6)
    }

    private func agentePropio(_ a: AgentePropio, _ toca: Bool) -> some View {
        Grupo(titulo: "Su agente propio") {
            FilaAjuste(titulo: a.id, detalle: a.frase) {
                if a.enMarcha { Giro().frame(width: 14, height: 14) } else if !a.listo, toca {
                    Button(a.reason == "agent_changed" ? "Volver a cerrarlo" : "Reintentar") {
                        hacer(.userAgentRetry)
                    }
                    .buttonStyle(Pildora(pequena: true, ocupado: guardando)).disabled(guardando)
                }
            }
            falloEn(.agente)
        }
    }

    @ViewBuilder private var aparatos: some View {
        let suyos = modelo.aparatos.filter { $0.user_id == persona.id }
        // Who may not read the devices is not told anything about them.
        if !modelo.sinPermiso(.aparatos) { Grupo(titulo: "Sus dispositivos") {
            if suyos.isEmpty {
                if modelo.sinLeer[.aparatos] != nil { Reintento(texto: "No se han podido leer.") { await modelo.releer([.aparatos]) }.modifier(EnFila()) } else {
                    Text("Todavía no ha entrado desde ninguno.").meta().modifier(EnFila())
                }
            }
            Filas(datos: suyos) { a in
                FilaAjuste(titulo: a.name, detalle: "\(a.tipo) · Última vez: \(Textos.ultimaVez(a.last_seen_at))") {
                    // This Mac's session is closed in Cuenta: taken away from here, the agent would be left without it.
                    if a.id == modelo.yo?.device?.id { Text("Este Mac").meta() } else if alcance.tiene("devices"), alcance.toca(persona) {
                        Button("Quitar…") { retira = a }.buttonStyle(Pildora(pequena: true)).accessibilityLabel("Quitar \(a.name)")
                    }
                }
            }
            falloEn(.aparatos)
        } }
    }

    @ViewBuilder private func falloEn(_ g: Donde) -> some View {
        if let f = falloAparte, f.en == g { Separador(); FraseFallo(texto: f.texto).modifier(EnFila()) }
    }

    private var cuenta: some View {
        Grupo(titulo: "Cuenta") {
            FilaAjuste(titulo: "Contraseña", detalle: claveCambiada ? "Cambiada. Los dispositivos donde ya entró siguen dentro." : "Los dispositivos donde ya entró siguen dentro.") {
                Button("Cambiar…") { cambiaClave = true }.buttonStyle(Pildora(pequena: true)).accessibilityLabel("Cambiar su contraseña")
            }
            if alcance.quita(persona) {
                Separador()
                FilaAjuste(titulo: persona.is_active ? "Quitarle el acceso" : "Devolverle el acceso",
                           detalle: persona.is_active ? "No podrá entrar. Se puede volver a dar." : "Vuelve a entrar con su contraseña de siempre.") {
                    Button(persona.is_active ? "Desactivar…" : "Activar") { if persona.is_active { desactiva = true } else { hacer(.userUpdate, activa: true) } }
                        .buttonStyle(Pildora(pequena: true, ocupado: guardando)).disabled(guardando)
                }
                Separador()
                FilaAjuste(titulo: "Borrar", detalle: "Se van su cuenta, sus dispositivos y sus conversaciones privadas.") {
                    Button("Borrar…") { borra = true }.buttonStyle(Pildora(pequena: true)).disabled(guardando).accessibilityLabel("Borrar a \(persona.display_name)")
                }
            }
            falloEn(.cuenta)
        }
    }

    private func guardar() {
        guard !guardando else { if !enviando { fallo = eleccion.ocupada(turno) }; return }
        guard puedeGuardar else { eleccion.falla(turno); return }
        (guardando, enviando, fallo) = (true, true, nil)
        let enviado = b, vieja = base, cuerpo = b.cambios(desde: base, modelo.roles)
        Task {
            let f = await modelo.escribir(.userUpdate, id: persona.id, cuerpo: cuerpo, releer: [.personas, .roles])
            (guardando, enviando) = (false, false)
            let leida = BorradorPersona(modelo.persona(persona.id) ?? persona)
            if f == nil || f?.incierta == true && enviado.cambios(desde: leida, modelo.roles).isEmpty {
                // Even if the re-read failed, what was sent is what there is.
                let nueva = enviado.sobre(leida, desde: vieja)
                // What was typed while it was being saved stays, unsaved.
                let limpio = b == enviado
                (b, base) = (limpio ? nueva : b.sobre(nueva, desde: enviado), nueva)
                AccessibilityNotification.Announcement("Guardado").post()
                eleccion.acaba(turno, limpio: limpio)
            } else {
                fallo = f.map(modelo.motivo)
                eleccion.falla(turno)
            }
        }
    }

    private func hacer(_ op: WireGatewayOp, activa: Bool? = nil) {
        (guardando, falloAparte) = (true, nil)
        let antes = persona.own_agent
        Task {
            let f = await modelo.escribir(op, id: persona.id, cuerpo: activa.map { ["is_active": $0] }, releer: [.personas, .aparatos])
            let hecho = activa != nil ? modelo.persona(persona.id)?.is_active == activa : f?.incierta == true && modelo.persona(persona.id)?.own_agent != antes
            falloAparte = hecho ? nil : f.map { (activa == nil ? .agente : .cuenta, modelo.motivo($0)) }
            guardando = false
        }
    }

    private func borrar() {
        (guardando, falloAparte) = (true, nil)
        Task {
            let f = await modelo.quitar(.userDelete, id: persona.id, releer: [.personas, .roles, .aparatos, .hogar]) { modelo.persona(persona.id) != nil }
            guardando = false
            if let f { falloAparte = (.cuenta, f) } else { eleccion.acaba(turno, abre: .abrir(nil)) }
        }
    }

    private func quitar(_ a: AparatoHogar) {
        falloAparte = nil
        Task {
            let f = await modelo.quitar(.deviceDelete, id: a.id, releer: [.aparatos, .hogar]) { modelo.aparato(a.id) != nil }
            falloAparte = f.map { (.aparatos, $0) }
        }
    }
}

/// A new password for someone, without the current one: also one's own, for who may manage people.
struct HojaContrasena: View {
    let modelo: ModeloHogar
    let id: String
    let titulo: String
    let texto: String
    let alAcabar: (Bool) -> Void

    var body: some View {
        HojaTexto(titulo: titulo, texto: texto, etiqueta: "Contraseña nueva", pista: "8 caracteres o más.", secreto: true, boton: "Cambiarla", vale: BorradorPersona.claveVale) { clave in
            let f = await modelo.escribir(.userPassword, id: id, cuerpo: ["password": clave], releer: [])
            alAcabar(f == nil)
            return f?.incierta == true ? "Fogar no ha contestado y no se sabe si la contraseña cambió. Vuelve a ponerla." : f.map(modelo.motivo)
        }
    }
}
