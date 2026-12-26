import FogarWire
import SwiftUI

/// The conversations, newest first, as the agent pushes them: «Nueva» on top, then a native
/// sidebar list (its selection, arrows, focus and VoiceOver are the system's, in the app's accent),
/// with «en marcha» on any where Fogar is answering now, on this Mac or another device (it also
/// moves to the top). With groups (IPC v15, OpenClaw's), one section per group; «Mover a grupo» in
/// each row's menu; renaming and deleting a group, in its header's menu, only for an administrator
/// (the gateway's `manage`). Nothing is kept by the app.
struct ListaConversaciones: View {
    @Environment(Conversacion.self) private var conv
    @Environment(AgentLink.self) private var agente
    /// The dialog open now, and what went wrong with the last change.
    @State private var dialogo: DialogoGrupo?
    @State private var nombre = ""
    @State private var borrando: String?
    @State private var error: String?

    /// Renaming and deleting rewrite everyone's conversations: administrators only.
    private var admin: Bool { agente.state.status?.account?.admin == true }
    /// A read-only account sees the groups but changes none.
    private var escribe: Bool { agente.state.status?.read_only != true }

    var body: some View {
        // The view's header and entry summary, not the view: they do not change per token.
        let abierta = conv.cabecera?.id
        let agentes = conv.agentes
        let predeterminado = conv.cabecera?.default_agent
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                // The title never wraps nor gives way: «Nueva» is an icon (named for VoiceOver and
                // in its tooltip), so they all fit the list's fixed width (280).
                Text("Conversaciones").font(Tipo.etiqueta).suave()
                    .lineLimit(1)
                    .fixedSize()
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Button { conv.nuevaAhora() } label: {
                    Label("Nueva conversación", systemImage: "square.and.pencil")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(Pildora(pequena: true))
                // Already new: nothing open and nothing shown (a failed create still can be cleared).
                // With agents but no default this device may use, one has to be chosen (the menu).
                .disabled(!conv.vivo || abierta == nil && conv.resumen.vacia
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
                        Image(systemName: "chevron.down")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(!conv.vivo)
                    .help("Empezar una conversación nueva con otro agente")
                    .accessibilityLabel("Nueva con un agente")
                }
                if conv.grupos != nil && escribe {
                    Button { pedirNombre(.crear(mover: nil)) } label: {
                        Label("Nuevo grupo", systemImage: "folder.badge.plus")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(Pildora(pequena: true))
                    .disabled(!conv.vivo)
                    .help("Crear un grupo de conversaciones")
                }
            }
            .padding(.horizontal, 14)
            List(selection: seleccion) {
                if let aviso = conv.avisoLista(listo: agente.state.status?.phase == .ready) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if aviso == .cargando {
                            Giro().frame(width: 12, height: 12).foregroundStyle(Color.huesoSuave)
                        } else if aviso == .fallida {
                            EstadoIcono(tono: .bad, tam: 12)
                        }
                        Text(Textos.avisoLista(aviso)).meta()
                            .lineLimit(nil) // a sidebar list cuts its rows at one line
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                    .selectionDisabled()
                }
                let secciones = Conversacion.secciones(conv.lista, catalogo: conv.grupos)
                ForEach(secciones) { seccion in
                    // One unnamed section is the list as it was: no header.
                    if secciones.count > 1 || seccion.grupo != nil {
                        Section { filas(seccion.conversaciones, abierta: abierta) } header: { encabezado(seccion.grupo) }
                    } else {
                        filas(seccion.conversaciones, abierta: abierta)
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
        }
        .padding(.top, 20)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Conversaciones")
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

    @ViewBuilder
    private func filas(_ conversaciones: [WireSummary], abierta: String?) -> some View {
        ForEach(conversaciones, id: \.id) { c in
            FilaConversacion(conversacion: c, primerMensaje: c.id == abierta ? conv.primerMensaje : nil)
                .tag(c.id)
                .selectionDisabled(!conv.vivo)
                // Offline: dimmed, as the rows will not open.
                .opacity(conv.vivo ? 1 : Medida.apagado)
                .contextMenu { menuMover(c) }
        }
    }

    /// A group's name over its conversations (or «Sin grupo»); its menu renames and deletes it.
    @ViewBuilder
    private func encabezado(_ grupo: String?) -> some View {
        let texto = Text(grupo ?? Textos.sinGrupo).font(Tipo.etiqueta).suave()
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(grupo ?? Textos.sinGrupo)
            .accessibilityAddTraits(.isHeader)
        if let grupo, admin {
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

/// A row: the title, and under it «en marcha» or «De toda la casa». Hierarchical colours, so the
/// system's selection (accent fill, white text) restyles them.
private struct FilaConversacion: View {
    let conversacion: WireSummary
    /// Names it while the gateway has no title (the open one only).
    let primerMensaje: String?

    var body: some View {
        let titulo = Textos.tituloConversacion(conversacion, primerMensaje: primerMensaje)
        VStack(alignment: .leading, spacing: 3) {
            Text(titulo)
                .font(Tipo.texto(14, peso: 550))
                .lineLimit(1)
                .foregroundStyle(.primary)
            if conversacion.running {
                HStack(spacing: 6) {
                    Brasa(tam: 6)
                    Text("en marcha").font(Tipo.meta).foregroundStyle(.secondary)
                }
            } else if !conversacion.private {
                Text("De toda la casa").font(Tipo.meta).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(titulo + (conversacion.running ? ", en marcha" : !conversacion.private ? ", de toda la casa" : ""))
    }
}
