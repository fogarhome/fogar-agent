import FogarWire
import SwiftUI

/// The conversations, newest first, as the agent pushes them: «Nueva» on top, then a native
/// sidebar list (its selection, arrows, focus and VoiceOver are the system's; its veil is ours),
/// with what waits for the person and where Fogar is answering now (on this Mac or another device)
/// in sections of their own on top. With groups (IPC v15, OpenClaw's), one section per group; «Mover a grupo» in
/// each row's menu, next to «Archivar» (gateway 5.39: «Archivados», at the end, shows them) and
/// «Eliminar…» (5.41); renaming and deleting a group, in its header's menu, only for an
/// administrator (the gateway's `manage`). Nothing is kept by the app.
struct ListaConversaciones: View {
    @Environment(Conversacion.self) private var conv
    @Environment(AgentLink.self) private var agente
    @Environment(Bandeja.self) private var bandeja
    @Environment(Navegacion.self) private var nav
    @FocusState private var enLista: Bool
    /// The dates of the rows count from here: moved on at midnight.
    @State private var hoy = Date.now
    /// The dialog open now, and what went wrong with the last change.
    @State private var dialogo: DialogoGrupo?
    @State private var nombre = ""
    @State private var borrando: String?
    @State private var error: String?
    @State private var aviso: AvisoEliminar?
    @State private var elimina: WireSummary?
    /// The list shows the archived ones instead.
    @State private var guardados = false

    private var archivados: Archivados { conv.archivados }
    /// Renaming and deleting rewrite everyone's conversations: administrators only.
    private var admin: Bool { agente.state.status?.account?.admin == true }
    /// A read-only account sees the groups but changes none.
    private var escribe: Bool { agente.state.status?.read_only != true }

    var body: some View {
        let _ = cuerpo("ListaConversaciones")
        let abierta = conv.cabecera?.id
        let listo = agente.state.status?.phase == .ready
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 2) {
                if guardados {
                    Button { guardados = false } label: { Label("Volver a los chats", systemImage: "chevron.left") }
                        .buttonStyle(BotonIcono())
                        .help("Volver a los chats")
                        .padding(.leading, -8)
                }
                Text(guardados ? "Archivados" : "Chats").titularFogar(18)
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: 8)
                if !guardados { BotonNueva() }
                if !guardados && conv.grupos != nil && escribe {
                    Button { pedirNombre(.crear(mover: nil)) } label: {
                        Label("Nuevo grupo", systemImage: "folder.badge.plus")
                    }
                    .buttonStyle(BotonIcono())
                    .disabled(!conv.vivo)
                    .help("Crear un grupo de chats")
                }
                BotonColumna()
            }
            .padding(.leading, 20)
            .padding(.trailing, 10)
            .frame(height: RootView.cabecera)
            List(selection: seleccion) {
                if guardados { filasGuardadas(abierta: abierta, listo: listo) } else { filasVivas(abierta: abierta, listo: listo) }
            }
            .listStyle(.sidebar)
            .focused($enLista)
            .scrollContentBackground(.hidden)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(guardados ? "Archivados" : "Chats")
        // Another account, or the gateway back (it may have been updated).
        .task(id: Sesion(cuenta: conv.cuenta, listo: listo)) {
            if listo { await archivados.mirar(agente.pasarela) }
        }
        .onChange(of: conv.cuenta) { guardados = false }
        // What is written in, or brought back on another device, returns to the list.
        .task(id: Vista(guardados: guardados, listo: listo, ids: guardados ? Set(conv.lista.map(\.id)) : [],
                        eliminando: archivados.eliminando)) {
            if guardados && listo { await archivados.seguir(agente.pasarela) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in hoy = .now }
        .alert(dialogo?.titulo ?? "", isPresented: abierto($dialogo)) {
            // Read now: the alert clears `dialogo` as it closes.
            let d = dialogo
            TextField("Nombre del grupo", text: $nombre)
            Button(d?.accion ?? "Aceptar") { confirmar(d) }
                .disabled(Conversacion.nombreGrupo(nombre) == nil)
            Button("Cancelar", role: .cancel) {}
        }
        .confirmationDialog("¿Borrar el grupo «\(borrando ?? "")»?", isPresented: abierto($borrando)) {
            // Read now: the dialog clears `borrando` as it closes.
            let g = borrando
            Button("Borrar grupo", role: .destructive) {
                if let g { hacer { await conv.borrarGrupo(g) } }
            }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text(Textos.borrarGrupoAviso(borrando ?? ""))
        }
        .confirmationDialog("¿Eliminar «\(elimina.map(nombre) ?? "")»?",
                            isPresented: abierto($elimina), presenting: elimina) { c in
            Button("Eliminar", role: .destructive) { Task { await archivados.eliminar(c.id, nombre: nombre(c), agente.pasarela) } }
            Button("Cancelar", role: .cancel) {}
        } message: { Text(Textos.eliminarChat(privado: $0.private)) }
        // One by one, and never over another dialog: it would be lost.
        .task(id: Turno(quedan: archivados.avisos.count, libre: libre)) {
            guard libre, !archivados.avisos.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(300)) // the one before has to leave
            if !Task.isCancelled { aviso = archivados.avisos.removeFirst() }
        }
        .alert(aviso?.titulo ?? "", isPresented: abierto($aviso)) {
            Button("Aceptar", role: .cancel) {}
        } message: {
            Text(aviso?.texto ?? "")
        }
        .alert("No se ha podido", isPresented: abierto($error)) {
            Button("Aceptar", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    /// The selection is what is open (or being opened); choosing a row asks the agent to open it.
    private var seleccion: Binding<String?> {
        Binding(get: { conv.abriendo ?? conv.cabecera?.id }, set: { nueva in
            guard let id = Self.aAbrir(nueva, abierta: conv.abriendo ?? conv.cabecera?.id, vivo: conv.vivo) else { return }
            conv.abrirAhora(id)
        })
    }

    /// What a new selection opens: nothing for a click on empty space, the open one, or offline.
    static func aAbrir(_ nueva: String?, abierta: String?, vivo: Bool) -> String? {
        guard vivo, let nueva, nueva != abierta else { return nil }
        return nueva
    }

    /// Why the list is not what it should be. Offline, with the way to see what is wrong.
    private func filaAviso(_ aviso: AvisoLista) -> some View {
        let caida = aviso == .sinAgente || aviso == .sinGateway
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            if aviso == .cargando {
                Giro().frame(width: 12, height: 12).foregroundStyle(Color.huesoSuave)
            } else if caida || aviso == .fallida {
                EstadoIcono(tono: .bad, tam: 12)
            }
            VStack(alignment: .leading, spacing: 4) {
                let s = agente.state.status
                let casa = [s?.account?.home, s?.gateway?.name].compactMap { $0 }.first { !$0.isEmpty }
                Text(Textos.avisoLista(aviso, casa: casa))
                    .font(Tipo.texto(13, peso: caida ? 600 : 400))
                    .foregroundStyle(caida ? Color.hueso : Color.huesoTenue)
                    .lineLimit(nil) // a sidebar list cuts its rows at one line
                    .fixedSize(horizontal: false, vertical: true)
                if caida {
                    Button("Ver conexión") { nav.abrirAjustes(.conexion) }.buttonStyle(EnlaceBoton()).font(Tipo.meta)
                }
            }
        }
        .accessibilityElement(children: caida ? .contain : .combine)
        .selectionDisabled()
    }

    private func filas(_ seccion: SeccionChats, abierta: String?, piden: [String: Int]) -> some View {
        ForEach(seccion.conversaciones, id: \.id) { c in
            FilaConversacion(conversacion: c, seccion: seccion.tipo, permisos: piden[c.id] ?? 0,
                             conGrupos: conv.grupos != nil, hoy: hoy,
                             primerMensaje: c.id == abierta ? conv.primerMensaje : nil,
                             eliminando: c.deleting || archivados.eliminando.contains(c.id))
                .tag(c.id)
                .background(SinResalte())
                .listRowBackground(velo(c.id == (conv.abriendo ?? abierta)))
                .selectionDisabled(!conv.vivo)
                // Offline: dimmed, as the rows will not open.
                .opacity(conv.vivo ? 1 : Medida.apagado)
                .contextMenu {
                    if !guardados { menuMover(c) }
                    menuArchivar(c)
                    menuEliminar(c)
                }
        }
    }

    /// As its row says it.
    private func nombre(_ c: WireSummary) -> String {
        Textos.tituloConversacion(c, primerMensaje: c.id == conv.cabecera?.id ? conv.primerMensaje : nil)
    }

    private var libre: Bool { aviso == nil && elimina == nil && dialogo == nil && borrando == nil && error == nil }
    private struct Turno: Equatable { let quedan: Int, libre: Bool }

    private struct Sesion: Equatable { let cuenta: Int, listo: Bool }
    private struct Vista: Equatable { let guardados: Bool, listo: Bool, ids: Set<String>, eliminando: Set<String> }

    @ViewBuilder
    private func filasVivas(abierta: String?, listo: Bool) -> some View {
        if let aviso = conv.avisoLista(listo: listo) { filaAviso(aviso) }
        let piden = Dictionary(grouping: bandeja.pendientes, by: \.conversation).mapValues(\.count)
        let secciones = Conversacion.seccionesChats(conv.lista, catalogo: conv.grupos, piden: piden,
                                                    enLinea: conv.vivo && listo)
        ForEach(secciones) { seccion in
            // One unnamed section is the list as it was: no header.
            if secciones.count > 1 || seccion.tipo != .grupo(nil) {
                Section {
                    filas(seccion, abierta: abierta, piden: piden)
                    if seccion.conversaciones.isEmpty {
                        Text("Sin conversaciones").font(Tipo.texto(12.5)).foregroundStyle(Color.huesoTenue)
                            .selectionDisabled()
                    }
                } header: { encabezado(seccion.tipo) }
            } else {
                filas(seccion, abierta: abierta, piden: piden)
            }
        }
        if archivados.disponible {
            Button { guardados = true } label: {
                HStack(spacing: 8) { Image(systemName: "archivebox"); Text("Archivados") }
                    .font(Tipo.texto(13)).foregroundStyle(Color.huesoSuave)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, 6)
            .selectionDisabled()
        }
    }

    @ViewBuilder
    private func filasGuardadas(abierta: String?, listo: Bool) -> some View {
        if let aviso = conv.avisoLista(listo: listo), aviso == .sinAgente || aviso == .sinGateway {
            filaAviso(aviso)
        } else if let fallo = archivados.fallo {
            FraseFallo(texto: fallo).selectionDisabled()
        } else if archivados.filas == nil {
            Giro().frame(width: 12, height: 12).foregroundStyle(Color.huesoSuave)
                .accessibilityLabel("Cargando los archivados").selectionDisabled()
        } else if archivados.filas?.isEmpty == true {
            Text("No hay chats archivados.").font(Tipo.texto(13)).foregroundStyle(Color.huesoTenue)
                .selectionDisabled()
        }
        filas(SeccionChats(tipo: .grupo(nil), conversaciones: archivados.filas ?? []), abierta: abierta, piden: [:])
    }

    /// The chosen row, as in every other list of the app; with the keyboard in the list, outlined.
    private func velo(_ elegida: Bool) -> some View {
        let forma = RoundedRectangle(cornerRadius: Medida.radioNodo)
        return forma.fill(elegida ? Color.veloAlto : .clear)
            .overlay { if elegida && enLista { forma.strokeBorder(Color.bordeControl, lineWidth: 1.5) } }
            .padding(.horizontal, 10)
    }

    /// A section's name over its chats; a group's menu renames and deletes it.
    @ViewBuilder
    private func encabezado(_ tipo: SeccionChats.Tipo) -> some View {
        let nombre = Textos.seccion(tipo, conGrupos: conv.grupos != nil)
        let texto = Text(nombre).font(Tipo.texto(12, peso: 600)).foregroundStyle(Color.huesoTenue)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(nombre)
            .accessibilityAddTraits(.isHeader)
        if case .grupo(let grupo?) = tipo, admin {
            texto.contextMenu {
                Button("Renombrar grupo…") { pedirNombre(.renombrar(grupo), inicial: grupo) }
                Button("Borrar grupo…", role: .destructive) { borrando = grupo }
            }
        } else {
            texto
        }
    }

    /// «Mover a grupo»: each group, a new one, or none. Before its first message a conversation has
    /// no session in OpenClaw: the menu says why instead.
    @ViewBuilder
    private func menuMover(_ c: WireSummary) -> some View {
        if let grupos = conv.grupos, escribe {
            if Conversacion.movible(c) {
                Menu("Mover a grupo") {
                    ForEach(grupos, id: \.self) { g in
                        Button { hacer { await conv.moverAGrupo(c.id, grupo: g) } } label: {
                            if g == c.group { Label(g, systemImage: "checkmark") } else { Text(g) }
                        }
                        .disabled(g == c.group)
                    }
                    if !grupos.isEmpty { Divider() }
                    Button("Nuevo grupo…") { pedirNombre(.crear(mover: c.id)) }
                }
                if c.group != nil {
                    Button("Quitar del grupo") { hacer { await conv.moverAGrupo(c.id, grupo: nil) } }
                }
            } else {
                Button(Textos.grupoSinMensajes) {}.disabled(true)
            }
        }
    }

    @ViewBuilder
    private func menuArchivar(_ c: WireSummary) -> some View {
        if archivados.disponible, escribe {
            let archivar = !guardados
            if archivar && conv.grupos != nil { Divider() }
            Button((archivar ? "Archivar" : "Desarchivar") + (c.private ? "" : " para toda la casa"),
                   systemImage: archivar ? "archivebox" : "tray.and.arrow.up") {
                hacer { await archivados.poner(c, archivado: archivar, agente.pasarela) }
            }
        }
    }

    /// One's own, whoever has it; the home's, who may. One left half way can be asked again.
    @ViewBuilder
    private func menuEliminar(_ c: WireSummary) -> some View {
        if archivados.elimina, escribe, c.private || agente.puede("chat.delete") {
            Button("Eliminar…", systemImage: "trash", role: .destructive) { elimina = c }
                .disabled(archivados.eliminando.contains(c.id))
        }
    }

    private func pedirNombre(_ d: DialogoGrupo, inicial: String = "") {
        nombre = inicial
        dialogo = d
    }

    private func confirmar(_ d: DialogoGrupo?) {
        let n = nombre
        switch d {
        case .crear(let mover?):
            // A new group from a row: moving into one OpenClaw does not have creates it.
            hacer { await conv.moverAGrupo(mover, grupo: n) }
        case .crear(nil):
            hacer { await conv.crearGrupo(n) }
        case .renombrar(let g):
            hacer { await conv.renombrarGrupo(g, a: n) }
        case nil:
            break
        }
    }

    private func hacer(_ op: @escaping @MainActor () async -> String?) {
        Task { @MainActor in
            if let fallo = await op() { error = fallo }
        }
    }

    /// A sheet bound to an optional: shown while it holds something, cleared when dismissed.
    private func abierto<T>(_ b: Binding<T?>) -> Binding<Bool> {
        Binding(get: { b.wrappedValue != nil }, set: { if !$0 { b.wrappedValue = nil } })
    }
}

/// Turns off the system's own highlight (tinted with the accent) of the list this row is in: the
/// selection, the arrows and VoiceOver stay the table's.
private struct SinResalte: NSViewRepresentable {
    final class Vista: NSView {
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); quitar() }
        func quitar() {
            var v = superview
            while let w = v, !(w is NSTableView) { v = w.superview }
            if let t = v as? NSTableView, t.selectionHighlightStyle != .none { t.selectionHighlightStyle = .none }
        }
    }

    func makeNSView(context: Context) -> Vista { Vista() }
    func updateNSView(_ v: Vista, context: Context) { v.quitar() }
}

/// «Nueva conversación» with the default agent and, when the gateway offers agents, the menu to
/// choose another. Together wherever they are: without a default, only the menu can start one.
struct BotonNueva: View {
    @Environment(Conversacion.self) private var conv

    var body: some View {
        let _ = cuerpo("BotonNueva")
        let agentes = conv.agentes
        let predeterminado = conv.cabecera?.default_agent
        HStack(spacing: 2) {
            Button { conv.nuevaAhora() } label: { Label("Nueva conversación", systemImage: "square.and.pencil") }
                .buttonStyle(BotonIcono())
                // Already new: nothing open and nothing shown (a failed create still can be cleared).
                // With agents but no default this device may use, one has to be chosen (the menu).
                .disabled(!conv.vivo || conv.cabecera?.id == nil && conv.resumen.vacia
                          || !agentes.isEmpty && predeterminado == nil)
                .help("Empezar una conversación nueva")
            if !agentes.isEmpty {
                // Also while already new: choosing another agent is the point.
                Menu {
                    ForEach(agentes, id: \.self) { a in
                        Button { conv.nuevaAhora(agente: a) } label: {
                            if a == predeterminado {
                                Label("\(a) (predeterminado)", systemImage: "checkmark")
                            } else {
                                Text(a)
                            }
                        }
                    }
                } label: {
                    Label("Nueva con un agente", systemImage: "chevron.down")
                }
                .menuStyle(.button)
                .buttonStyle(BotonIcono())
                .menuIndicator(.hidden)
                .fixedSize()
                .disabled(!conv.vivo)
                .help("Empezar una conversación nueva con otro agente")
                .accessibilityLabel("Nueva con un agente")
            }
        }
    }
}

/// Which name the dialog asks for.
private enum DialogoGrupo: Equatable {
    /// `mover`: the conversation that goes into it once created.
    case crear(mover: String?)
    case renombrar(String)

    var titulo: String {
        switch self {
        case .crear: "Nuevo grupo"
        case .renombrar(let g): "Renombrar «\(g)»"
        }
    }

    var accion: String {
        switch self {
        case .crear(let mover): mover == nil ? "Crear" : "Crear y mover"
        case .renombrar: "Renombrar"
        }
    }
}

/// A row: the title and when it last moved; in the two sections on top, instead of when, what is
/// going on and its group.
private struct FilaConversacion: View {
    let conversacion: WireSummary
    let seccion: SeccionChats.Tipo
    let permisos: Int
    let conGrupos: Bool
    let hoy: Date
    /// Names it while the gateway has no title (the open one only).
    let primerMensaje: String?
    let eliminando: Bool

    var body: some View {
        let _ = cuerpo("FilaConversacion")
        let titulo = Textos.tituloConversacion(conversacion, primerMensaje: primerMensaje)
        let fecha = eliminando ? "Eliminándose…" : conversacion.last_turn_at.flatMap { Textos.cuando($0, ahora: hoy) }
        let pasa: String? = switch seccion {
        case _ where eliminando: nil
        case .espera: Textos.pidePermiso(permisos)
        case .marcha: "en marcha"
        case .grupo: nil
        }
        let grupo = conGrupos ? conversacion.group ?? Textos.sinGrupo : nil
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(titulo).font(Tipo.texto(14, peso: 600)).foregroundStyle(.primary).lineLimit(1)
                Spacer(minLength: 0)
                if !conversacion.private {
                    Image(systemName: "person.2").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                        .help("De toda la casa")
                }
                if pasa == nil, let fecha {
                    Text(fecha).font(Tipo.texto(12)).foregroundStyle(.secondary).monospacedDigit().fixedSize()
                }
            }
            if let pasa {
                HStack(spacing: 7) {
                    GlifoLinea(signo: seccion == .espera ? .puerta : .marcha)
                    Text([pasa, grupo].compactMap { $0 }.joined(separator: " · "))
                        .font(Tipo.texto(13, peso: seccion == .espera ? 600 : 400))
                        .foregroundStyle(seccion == .espera ? .primary : .secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([titulo, pasa ?? fecha, conversacion.private ? nil : "de toda la casa"]
            .compactMap { $0 }.joined(separator: ", "))
    }
}
