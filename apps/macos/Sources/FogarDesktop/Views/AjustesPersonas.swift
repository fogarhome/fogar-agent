import FogarWire
import SwiftUI

/// Personas: who is in the home, by role, and what each role may do.
struct AjustesPersonas: View {
    @Environment(AgentLink.self) private var link
    var body: some View { PorCuenta { PaginaPersonas(link.pasarela) } }
}

private struct PaginaPersonas: View {
    enum Sitio: Hashable {
        case lista, nueva, persona(String), rol(String)
        /// A new role, maybe a copy of that one.
        case rolNuevo(copiaDe: String?)
    }

    @Environment(AgentLink.self) private var link
    @Environment(\.ventanaVisible) private var visible
    @State private var modelo: ModeloHogar
    @State private var sitio = Sitio.lista
    @State private var arriba = true

    init(_ p: Pasarela) {
        _modelo = State(initialValue: ModeloHogar(p, esencial: [.yo, .personas, .roles], extra: [.agentes, .aparatos, .hogar]))
    }

    var body: some View {
        let aqui = sitio
        // What a page had under way may end with another already open: only the one on screen moves.
        let ir: (Sitio) -> Void = { if sitio == aqui { sitio = $0 } }
        Group {
            switch sitio {
            case .lista: lista
            case .nueva: PersonaNueva(modelo: modelo, ir: ir)
            case .persona(let id):
                if let p = modelo.persona(id), let a = modelo.alcance { FichaPersona(modelo: modelo, persona: p, alcance: a, ir: ir) } else { yaNo("Esa persona ya no está") }
            case .rol(let id):
                if let r = modelo.roles[id], let a = modelo.alcance { FichaRol(modelo: modelo, rol: r, alcance: a, ir: ir) } else { yaNo("Ese rol ya no existe") }
            case .rolNuevo(let de):
                if let a = modelo.alcance { FichaRol(modelo: modelo, copia: de.flatMap { modelo.roles[$0] }, alcance: a, ir: ir) }
            }
        }
        .id(sitio)
        .modifier(SitioAcciones(caben: 720, arriba: $arriba))
        .carga(modelo, link)
        // An agent being made goes on by itself: looked at only while it is on screen.
        .task(id: visible && modelo.personas.contains { $0.own_agent?.enMarcha == true }) {
            var fallos = 0
            while !Task.isCancelled, visible, modelo.personas.contains(where: { $0.own_agent?.enMarcha == true }) {
                // Waiting for someone to give OpenClaw's permission is not a matter of seconds.
                let prisa = modelo.personas.contains { $0.own_agent?.enMarcha == true && $0.own_agent?.reason == nil }
                try? await Task.sleep(for: prisa ? Pasarela.espera(fallos: fallos) : .seconds(30))
                if !Task.isCancelled { fallos = await modelo.releer([.personas]) == nil ? 0 : fallos + 1 }
            }
        }
    }

    private func ir(_ s: Sitio) { sitio = s }

    private func yaNo(_ que: String) -> some View {
        Pagina(titulo: "Personas", volver: ("Personas", { ir(.lista) })) { Grupo { FilaAjuste(titulo: que) {} } }
    }

    private var lista: some View {
        Pagina(titulo: "Personas") {
            if arriba { acciones }
        } contenido: {
            SegunCarga(modelo: modelo) {
                if !arriba { HStack(spacing: 8) { acciones } }
                ForEach(modelo.roles.roles) { r in
                    let suyas = modelo.personas.filter { $0.rol == r.id }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(r.name).font(Tipo.texto(14, peso: 600)).foregroundStyle(Color.hueso).lineLimit(1)
                                .accessibilityAddTraits(.isHeader)
                            Spacer(minLength: 12)
                            Button("Permisos") { ir(.rol(r.id)) }.buttonStyle(EnlaceBoton()).font(Tipo.texto(13, peso: 550))
                                .accessibilityLabel("Permisos de \(r.name)")
                        }
                        .padding(.horizontal, 16)
                        Grupo {
                            if suyas.isEmpty { Text("Nadie todavía").meta().modifier(EnFila()) }
                            Filas(datos: suyas) { p in FilaAbrir(titulo: p.display_name, detalle: detalle(p)) { ir(.persona(p.id)) } }
                        }
                    }
                }
                if modelo.hogar != nil { AvisosHogar(modelo: modelo) }
            }
        }
    }

    @ViewBuilder private var acciones: some View {
        if modelo.carga == .lista, let a = modelo.alcance {
            if a.tiene("roles") { Button("Crear un rol") { ir(.rolNuevo(copiaDe: nil)) }.buttonStyle(Pildora(pequena: true)) }
            if a.tiene("people") { Button("Añadir una persona") { ir(.nueva) }.buttonStyle(Pildora(variante: .principal, pequena: true)) }
        }
    }

    private func detalle(_ p: Persona) -> String {
        var d = ["Entra como «\(p.username)»"]
        if let suyo = p.own_agent {
            d.append(suyo.listo ? "Su agente es «\(suyo.id)»" : "Su agente «\(suyo.id)» no está listo")
        } else if p.role != "owner", let a = p.allowed_agents {
            d.append(a.isEmpty ? "Sin agentes" : "Solo \(Textos.enumerar(a))")
            if a.count > 1, let q = p.agent { d.append("La atiende \(q)") }
        }
        if !p.is_active { d.append("Sin acceso ahora") }
        return d.joined(separator: " · ")
    }
}

/// Where the home's own notices sound.
private struct AvisosHogar: View {
    let modelo: ModeloHogar
    @Environment(AgentLink.self) private var link
    @State private var guardando = false
    @State private var fallo: String?

    var body: some View {
        let elegido = modelo.hogar?.notify_client_id
        Grupo(titulo: "Avisos del hogar", pie: modelo.hogar?.agent.map { "Lo común lo atiende «\($0)»." }) {
            FilaAjuste(titulo: "Suenan en",
                       detalle: elegido == nil ? "Sin uno elegido, los recordatorios no suenan en ningún sitio: solo se leen."
                           : "Ahí suenan los recordatorios y lo que Fogar dice por su cuenta.", fallo: fallo) {
                if link.puede("settings"), !modelo.aparatos.isEmpty {
                    SelectorPildora(titulo: "Los avisos del hogar suenan en", opciones: [("", "Ninguno")] + opciones, vacio: "Un dispositivo que ya no está", elegida: elegido ?? "") { id in
                        guard id != elegido ?? "" else { return }
                        guardando = true
                        Task {
                            let f = await modelo.escribir(.homeUpdate, cuerpo: ["notify_client_id": id.isEmpty ? NSNull() : id as Any], releer: [.hogar, .aparatos])
                            // Without an answer, what was read again tells whether it was done.
                            fallo = f.flatMap { modelo.hogar?.notify_client_id ?? "" == id ? nil : modelo.motivo($0) }
                            guardando = false
                        }
                    }
                    .disabled(guardando)
                } else {
                    Text(elegido.map { modelo.aparato($0)?.name ?? "Elegido" } ?? "Ninguno").font(Tipo.cuerpo).foregroundStyle(Color.huesoSuave).lineLimit(1)
                }
            }
        }
    }

    /// The home's; someone's own only if it is the one chosen, so it is not taken for «Ninguno».
    private var opciones: [(id: String, nombre: String)] {
        modelo.aparatos.filter { $0.id == modelo.hogar?.notify_client_id || $0.is_active && $0.user_id == nil && $0.push_enabled != false }.map { a in
            let notas = [modelo.duena(a), a.output_mode?.contains("audio") == false ? "solo texto, no suena" : nil, a.is_active ? nil : "desactivado"].compactMap(\.self)
            return (a.id, notas.isEmpty ? a.name : "\(a.name) (\(notas.joined(separator: ", ")))")
        }
    }
}

/// Which agents someone may use: all, some, or (someone new) one of their own.
private struct EditorAgentes: View {
    let modelo: ModeloHogar
    let alcance: Alcance
    @Binding var borrador: BorradorPersona
    var nueva = false
    var error: String?

    private enum Modo: Hashable { case todos, solo, propio }

    var body: some View {
        // What they already have stays on the list, even if this account cannot give it.
        let lista = modelo.repartibles + actuales.filter { !modelo.repartibles.contains($0) }
        VStack(alignment: .leading, spacing: 8) {
            Text("Agentes que puede usar").font(Tipo.texto(15, peso: 450)).foregroundStyle(Color.hueso).padding(.horizontal, 16)
            Segmentado(titulo: "Agentes que puede usar",
                       opciones: (alcance.agentes == nil ? [(Modo.todos, "Todos")] : []) + [(.solo, "Solo estos")] + (nueva ? [(.propio, "Uno propio")] : []),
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
                .padding(.leading, 28)
                if actuales.count > 1 {
                    FilaForma(titulo: "La atiende") {
                        SelectorPildora(titulo: "La atiende", opciones: actuales.map { ($0, $0) }, elegida: borrador.atiende) { borrador.atiende = $0 }
                    }
                }
            }
            if let error { FraseFallo(texto: error).padding(.horizontal, 16) }
        }
        .padding(.vertical, 6)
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

private struct PersonaNueva: View {
    let modelo: ModeloHogar
    let ir: (PaginaPersonas.Sitio) -> Void
    @State private var b = BorradorPersona()
    @State private var usuario = ""
    @State private var clave = ""
    @State private var nombreAgente = ""
    @State private var modeloAgente = ""
    @State private var modelos: ModelosAgente?
    @State private var intentado = false
    @State private var guardando = false
    @State private var fallo: String?
    @State private var saliendo = false

    var body: some View {
        let e = errores
        Pagina(titulo: "Añadir una persona", volver: ("Personas", { if vacia { ir(.lista) } else { saliendo = true } })) {
            Text("Entrará con este usuario y esta contraseña.").entrada()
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
                    VStack(alignment: .leading, spacing: 0) {
                        FilaForma(titulo: "Rol") {
                            SelectorPildora(titulo: "Rol", opciones: a.daRoles.map { ($0.id, $0.name) }, elegida: b.rol) { b.pasar(a: $0, base: nil) }
                        }
                        if b.rol != "owner", modelo.roles[b.rol]?.permissions.contains("chat") == true {
                            EditorAgentes(modelo: modelo, alcance: a, borrador: $b, nueva: true, error: intentado ? e.agentes : nil)
                            if b.agentes == .propio { propio }
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        }
        .barraGuardar(true, boton: "Añadir", guardando: guardando, fallo: fallo, guardar: anadir, descartar: { if vacia { ir(.lista) } else { saliendo = true } })
        .declaraSinGuardar(!vacia)
        .confirmationDialog("¿Dejarlo sin añadir a nadie?", isPresented: $saliendo) {
            Button("Dejarlo", role: .destructive) { ir(.lista) }
            Button("Seguir aquí", role: .cancel) {}
        } message: { Text("Lo que has escrito se pierde.") }
        .onDisappear { clave = "" }
    }

    private var vacia: Bool { b == BorradorPersona() && usuario.isEmpty && clave.isEmpty }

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
        guard !guardando, [e.nombre, e.usuario, e.clave, e.agentes].allSatisfy({ $0 == nil }) else { return }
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
                ir(.persona(p.id))
            } else { fallo = f.map(modelo.motivo) ?? "Se ha añadido, pero la lista no se ha podido leer. Vuelve a abrir Personas." }
        }
    }
}

// MARK: One person

private struct FichaPersona: View {
    let modelo: ModeloHogar
    let persona: Persona
    let alcance: Alcance
    let ir: (PaginaPersonas.Sitio) -> Void
    @State private var base: BorradorPersona
    @State private var b: BorradorPersona
    @State private var guardando = false
    @State private var fallo: String?
    /// What failed apart from the form, in the group where it was pressed.
    private enum Donde { case agente, aparatos, cuenta }
    @State private var falloAparte: (en: Donde, texto: String)?
    @State private var desactiva = false
    @State private var saliendo = false
    @State private var saleAlGuardar = false
    @State private var cambiaRol = false
    @State private var cambiaClave = false
    @State private var borra = false
    @State private var retira: AparatoHogar?
    @State private var claveCambiada = false

    init(modelo: ModeloHogar, persona: Persona, alcance: Alcance, ir: @escaping (PaginaPersonas.Sitio) -> Void) {
        (self.modelo, self.persona, self.alcance, self.ir) = (modelo, persona, alcance, ir)
        _base = State(initialValue: BorradorPersona(persona))
        _b = State(initialValue: BorradorPersona(persona))
    }

    private var yo: Bool { persona.id == alcance.yo }
    private var cambios: [String: Any] { b.cambios(desde: base, modelo.roles) }
    private var errorNombre: String? { b.nombreLimpio.isEmpty ? "Pon un nombre" : b.nombreLimpio.count > 200 ? "Es demasiado largo" : nil }
    private var errorAgentes: String? { persona.own_agent == nil ? b.faltanAgentes(modelo.roles, base: base) : nil }
    private var puedeGuardar: Bool { errorNombre == nil && errorAgentes == nil }

    var body: some View {
        let toca = alcance.toca(persona) && alcance.tiene("people")
        Pagina(titulo: persona.display_name, volver: ("Personas", { if cambios.isEmpty { ir(.lista) } else { saliendo = true } })) {
            Text("Entra como «\(persona.username)»\(persona.is_active ? "" : ". No puede entrar: está sin acceso")").entrada()
            Grupo {
                if toca { CampoForma(titulo: "Nombre", texto: $b.nombre, error: errorNombre).padding(.vertical, 6) } else {
                    Text("Puede algo que tú no, así que solo la cambia un dueño o alguien que pueda lo mismo.").meta()
                        .fixedSize(horizontal: false, vertical: true).modifier(EnFila())
                }
            }
            Grupo(titulo: "Qué puede hacer") { permisos(toca) }
            if let suyo = persona.own_agent { agentePropio(suyo, toca) }
            aparatos
            if toca, !yo { cuenta }
        }
        .barraGuardar(!cambios.isEmpty, puede: puedeGuardar, guardando: guardando, fallo: fallo, guardar: guardar, descartar: { (b, fallo) = (base, nil) })
        // What the gateway has now, with my unsaved changes on top.
        .onChange(of: persona) { _, p in
            let nueva = BorradorPersona(p)
            (b, base) = (b.sobre(nueva, desde: base), nueva)
        }
        .declaraSinGuardar(!cambios.isEmpty)
        .preguntaSinGuardar($saliendo, puede: puedeGuardar, guardar: { saleAlGuardar = true; guardar() }) { ir(.lista) }
        .confirmationDialog("¿Pasar a \(persona.display_name) a «\(modelo.roles[b.rol]?.name ?? "")»?", isPresented: $cambiaRol) {
            Button("Cambiar el rol", action: enviar)
            Button("Cancelar", role: .cancel) { saleAlGuardar = false }
        } message: { Text(modelo.roles.diferencia(modelo.roles[base.rol]?.permissions ?? [], modelo.roles[b.rol]?.permissions ?? [])) }
        .sheet(isPresented: $cambiaClave) {
            HojaTexto(titulo: "Contraseña nueva para \(persona.display_name)", texto: "Los dispositivos donde ya entró siguen dentro.",
                      etiqueta: "Contraseña nueva", pista: "8 caracteres o más.", secreto: true, boton: "Cambiarla", vale: BorradorPersona.claveVale) { clave in
                let f = await modelo.escribir(.userPassword, id: persona.id, cuerpo: ["password": clave], releer: [])
                claveCambiada = f == nil
                return f?.incierta == true ? "Fogar no ha contestado y no se sabe si la contraseña cambió. Vuelve a ponerla." : f.map(modelo.motivo)
            }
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

    @ViewBuilder private func permisos(_ toca: Bool) -> some View {
        let rol = modelo.roles[persona.rol]?.name ?? Textos.rol(persona.role)
        if yo {
            Text("\(rol). Tu propio rol y tus agentes los cambia otra persona.").font(Tipo.cuerpo).foregroundStyle(Color.hueso)
                .fixedSize(horizontal: false, vertical: true).modifier(EnFila())
        } else if !toca {
            Text(rol).font(Tipo.cuerpo).foregroundStyle(Color.hueso).modifier(EnFila())
        } else {
            VStack(alignment: .leading, spacing: 0) {
                FilaForma(titulo: "Rol", pista: alcance.quita(persona) && alcance.tiene("roles") ? nil : "Su rol lo cambia quien pueda asignar roles.") {
                    if alcance.quita(persona), alcance.tiene("roles") {
                        // Who has an agent of their own cannot be an owner, who has them all.
                        let dan = alcance.daRoles.filter { $0.id != "owner" || persona.own_agent == nil }
                        SelectorPildora(titulo: "Rol", opciones: dan.map { ($0.id, $0.name) }, vacio: rol, elegida: b.rol) { b.pasar(a: $0, base: base) }
                    } else { Text(rol).font(Tipo.cuerpo).foregroundStyle(Color.hueso) }
                }
                if b.rol == "owner" {
                    Text("Un dueño puede usar todos los agentes.").meta().padding(.horizontal, 16).padding(.vertical, 6)
                } else if persona.own_agent == nil, modelo.roles[b.rol]?.permissions.contains("chat") == true {
                    EditorAgentes(modelo: modelo, alcance: alcance, borrador: $b, error: cambios.isEmpty && b.agentes != .sinElegir ? nil : errorAgentes)
                }
            }
            .padding(.vertical, 6)
        }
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
        guard puedeGuardar, !guardando else { return }
        if b.rol != base.rol { cambiaRol = true } else { enviar() }
    }

    private func enviar() {
        (guardando, fallo) = (true, nil)
        let enviado = b, vieja = base, cuerpo = b.cambios(desde: base, modelo.roles)
        Task {
            let f = await modelo.escribir(.userUpdate, id: persona.id, cuerpo: cuerpo, releer: [.personas, .roles])
            guardando = false
            let leida = BorradorPersona(modelo.persona(persona.id) ?? persona)
            if f == nil || f?.incierta == true && enviado.cambios(desde: leida, modelo.roles).isEmpty {
                // Even if the re-read failed, what was sent is what there is.
                let nueva = enviado.sobre(leida, desde: vieja)
                // What was typed while it was being saved stays, unsaved.
                (b, base) = (b == enviado ? nueva : b.sobre(nueva, desde: enviado), nueva)
                AccessibilityNotification.Announcement("Guardado").post()
                if saleAlGuardar { ir(.lista) }
            } else { fallo = f.map(modelo.motivo) }
            saleAlGuardar = false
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
            if let f { falloAparte = (.cuenta, f) } else { ir(.lista) }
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

// MARK: One role

private struct FichaRol: View {
    let modelo: ModeloHogar
    /// nil: a new one.
    let rol: Rol?
    let alcance: Alcance
    let ir: (PaginaPersonas.Sitio) -> Void
    @State private var base: BorradorRol
    @State private var b: BorradorRol
    @State private var guardando = false
    @State private var fallo: String?
    @State private var falloRol: String?
    @State private var saliendo = false
    @State private var saleAlGuardar = false
    /// Where the person was going when asked about what is not saved.
    @State private var destino = PaginaPersonas.Sitio.lista
    @State private var confirma = false
    @State private var quita = false
    @State private var pasa: Persona?

    init(modelo: ModeloHogar, rol: Rol? = nil, copia: Rol? = nil, alcance: Alcance, ir: @escaping (PaginaPersonas.Sitio) -> Void) {
        (self.modelo, self.rol, self.alcance, self.ir) = (modelo, rol, alcance, ir)
        let inicial = rol.map { BorradorRol(nombre: $0.name, permisos: $0.permissions) } ?? BorradorRol()
        _base = State(initialValue: inicial)
        // A copy, only with what this account can give.
        _b = State(initialValue: copia.map { c in
            let da = c.permissions.filter(alcance.tiene)
            return BorradorRol(nombre: "Copia de \(c.name)", permisos: modelo.roles.permissions.map(\.id).filter(da.contains))
        } ?? inicial)
    }

    private func salir(a s: PaginaPersonas.Sitio) {
        if cambios.isEmpty { ir(s) } else { (destino, saliendo) = (s, true) }
    }

    private var gente: [Persona] { rol.map { r in modelo.personas.filter { $0.rol == r.id } } ?? [] }
    private var cambios: [String: Any] { b.cambios(desde: base) }
    private var errorNombre: String? {
        if b.nombreLimpio.isEmpty { return "Pon un nombre" }
        if b.nombreLimpio.count > 60 { return "Es demasiado largo" }
        let otro = modelo.roles.roles.contains { $0.id != rol?.id && $0.name.caseInsensitiveCompare(b.nombreLimpio) == .orderedSame }
        return otro ? "Ya hay un rol con ese nombre" : nil
    }

    var body: some View {
        let mio = modelo.persona(alcance.yo)?.rol
        let edita = rol.map { alcance.edita($0, mio: mio) } ?? alcance.tiene("roles")
        Pagina(titulo: rol?.name ?? "Crear un rol", volver: ("Personas", { salir(a: .lista) })) {
            let conNombre = rol?.builtin != true && edita
            Text(nota(mio, edita)).entrada()
            if conNombre {
                Grupo { CampoForma(titulo: "Nombre del rol", texto: $b.nombre, error: cambios.isEmpty ? nil : errorNombre).padding(.vertical, 6) }
            }
            if let rol { quien(rol) }
            ForEach(modelo.roles.grupos, id: \.nombre) { g in
                Grupo(titulo: g.nombre) {
                    VStack(spacing: 0) {
                        ForEach(g.permisos) { p in
                            Casilla(titulo: p.label, detalle: p.hint, bloqueo: alcance.bloqueo(p, con: b.permisos), marcada: b.permisos.contains(p.id)) {
                                b.permisos = modelo.roles.alternar(b.permisos, p.id, $0)
                            }
                        }
                    }
                    .padding(.vertical, 6)
                    .disabled(!edita)
                }
            }
            if let rol, alcance.tiene("roles") { este(rol, edita) }
        }
        .barraGuardar(rol == nil || !cambios.isEmpty, boton: rol == nil ? "Crear" : "Guardar", puede: errorNombre == nil, guardando: guardando, fallo: fallo,
                      guardar: guardar, descartar: { if rol == nil { salir(a: .lista) } else { (b, fallo) = (base, nil) } })
        .onChange(of: rol) { _, r in
            guard let r else { return }
            let nuevo = BorradorRol(nombre: r.name, permisos: r.permissions)
            (b, base) = (b.sobre(nuevo, desde: base, modelo.roles), nuevo)
        }
        .declaraSinGuardar(!cambios.isEmpty)
        .preguntaSinGuardar($saliendo, puede: errorNombre == nil, guardar: { saleAlGuardar = true; guardar() }) { ir(destino) }
        .confirmationDialog("¿Cambiar lo que puede hacer «\(rol?.name ?? "")»?", isPresented: $confirma) {
            Button("Guardar", action: enviar)
            Button("Cancelar", role: .cancel) { saleAlGuardar = false }
        } message: { Text("Afecta a \(nombres).\n\(modelo.roles.diferencia(base.permisos, b.permisos))") }
        .confirmationDialog(rol?.builtin == true ? "¿Dejar «\(rol?.name ?? "")» como venía?" : "¿Borrar el rol «\(rol?.name ?? "")»?", isPresented: $quita) {
            Button(rol?.builtin == true ? "Dejarlo como venía" : "Borrar", role: .destructive, action: quitar)
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text(rol?.builtin == true ? "\(gente.isEmpty ? "" : "Afecta a \(nombres). ")Se pierden tus ajustes." : "No lo tiene nadie. No se puede deshacer.")
        }
        .confirmationDialog("¿Pasar a \(pasa?.display_name ?? "") a «\(rol?.name ?? "")»?", isPresented: Binding(get: { pasa != nil }, set: { if !$0 { pasa = nil } }), presenting: pasa) { p in
            Button("Cambiar el rol") { pasar(p) }
            Button("Cancelar", role: .cancel) {}
        } message: { p in Text(modelo.roles.diferencia(modelo.roles[p.rol]?.permissions ?? [], rol?.permissions ?? [])) }
    }

    private var nombres: String {
        let n = gente.map(\.display_name)
        return n.count > 6 ? "\(n.count) personas" : Textos.enumerar(n)
    }

    private func nota(_ mio: String?, _ edita: Bool) -> String {
        guard let rol else { return "Un rol propio de este Fogar. Luego se lo pones a quien quieras." }
        if rol.id == "owner" { return "De serie. Puede con todo y no se cambia." }
        if rol.id == mio { return "Es el tuyo: lo cambia otra persona." }
        if !alcance.tiene("roles") { return "Lo cambia quien pueda crear y asignar roles." }
        if !edita { return "Puede algo que tú no, así que lo cambia un dueño." }
        return !rol.builtin ? "Un rol propio de este Fogar." : rol.adjusted ? "De serie, ajustado." : "De serie. Se puede ajustar y volver a como venía."
    }

    @ViewBuilder private func quien(_ rol: Rol) -> some View {
        // Who stops being an owner chooses agents again: that is done in their own page.
        let otras = alcance.tiene("roles") && alcance.daRoles.contains(rol)
            ? modelo.personas.filter { $0.rol != rol.id && $0.role != "owner" && alcance.quita($0) && (rol.id != "owner" || $0.own_agent == nil) } : []
        Grupo(titulo: "Quién lo tiene") {
            if gente.isEmpty { Text("Nadie todavía").meta().modifier(EnFila()) }
            Filas(datos: gente) { p in FilaAbrir(titulo: p.display_name) { salir(a: .persona(p.id)) } }
            if !otras.isEmpty {
                Separador()
                FilaAjuste(titulo: "Pasar a alguien a este rol") {
                    SelectorPildora(titulo: "Pasar a alguien a este rol", opciones: otras.map { ($0.id, $0.display_name) }, vacio: "Elige a una persona", elegida: nil) { id in
                        pasa = modelo.persona(id)
                    }
                    // Its permissions are about to change: first those, then the people.
                    .disabled(guardando || !cambios.isEmpty)
                }
            }
        }
    }

    private func este(_ rol: Rol, _ edita: Bool) -> some View {
        Grupo(titulo: "Este rol") {
            FilaAjuste(titulo: "Hacer una copia", detalle: "Empieza otro rol con estos permisos.") {
                Button("Copiar") { ir(.rolNuevo(copiaDe: rol.id)) }.buttonStyle(Pildora(pequena: true)).disabled(!cambios.isEmpty)
            }
            if edita, rol.adjusted {
                Separador()
                FilaAjuste(titulo: "Volver a como venía", detalle: "Se pierden tus ajustes.") {
                    Button("Volver…") { quita = true }.buttonStyle(Pildora(pequena: true, ocupado: guardando)).disabled(guardando)
                }
            } else if edita, !rol.builtin {
                Separador()
                FilaAjuste(titulo: "Borrar rol", detalle: gente.isEmpty ? "No lo tiene nadie." : "Para borrarlo, pasa antes a \(nombres) a otro rol.") {
                    Button("Borrar…") { quita = true }.buttonStyle(Pildora(pequena: true, ocupado: guardando)).disabled(guardando || !gente.isEmpty)
                }
            }
            if let falloRol { Separador(); FraseFallo(texto: falloRol).modifier(EnFila()) }
        }
    }

    private func guardar() {
        guard errorNombre == nil, !guardando else { return }
        if rol != nil, cambios["permissions"] != nil, !gente.isEmpty { confirma = true } else { enviar() }
    }

    private func enviar() {
        (guardando, fallo) = (true, nil)
        let enviado = b, viejo = base, nombre = b.nombreLimpio
        var cuerpo = b.cambios(desde: base)
        if rol == nil { cuerpo["permissions"] = b.permisos }
        Task { [cuerpo] in
            let f = await modelo.escribir(rol == nil ? .roleCreate : .roleUpdate, id: rol?.id, cuerpo: cuerpo, releer: [.roles])
            guardando = false
            if rol == nil {
                if f == nil || f?.incierta == true, let r = modelo.roles.roles.first(where: { $0.name == nombre }) { ir(saleAlGuardar ? destino : .rol(r.id)) } else {
                    saleAlGuardar = false
                    fallo = f.map(modelo.motivo) ?? "Se ha creado, pero la lista no se ha podido leer. Vuelve a abrir Personas."
                }
                return
            }
            let leido = rol.flatMap { modelo.roles[$0.id] }.map { BorradorRol(nombre: $0.name, permisos: $0.permissions) } ?? viejo
            if f == nil || f?.incierta == true && enviado.cambios(desde: leido).isEmpty {
                let r = enviado.sobre(leido, desde: viejo, modelo.roles)
                (b, base) = (b == enviado ? r : b.sobre(r, desde: enviado, modelo.roles), r)
                AccessibilityNotification.Announcement("Guardado").post()
                if saleAlGuardar { ir(destino) }
            } else { fallo = f.map(modelo.motivo) }
            saleAlGuardar = false
        }
    }

    private func quitar() {
        guard let rol else { return }
        (guardando, falloRol) = (true, nil)
        Task {
            let f = await modelo.quitar(.roleDelete, id: rol.id, releer: [.roles]) {
                modelo.roles[rol.id].map { !rol.builtin || $0.adjusted } ?? false
            }
            guardando = false
            if let f { falloRol = f } else if !rol.builtin { ir(.lista) }
        }
    }

    private func pasar(_ p: Persona) {
        guard let rol else { return }
        (guardando, falloRol) = (true, nil)
        Task {
            let f = await modelo.escribir(.userUpdate, id: p.id, cuerpo: BorradorPersona.comoRol(rol), releer: [.personas, .roles])
            falloRol = modelo.persona(p.id)?.rol == rol.id ? nil : f.map(modelo.motivo)
            guardando = false
        }
    }
}
