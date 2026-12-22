import FogarWire
import SwiftUI

/// The conversations, newest first, as the agent pushes them: «Nueva» on top, the open one on piedra
/// alta (like the sidebar's sections), and «en marcha» on any where Fogar is answering now, on this
/// Mac or another device (it also moves to the top). With groups (IPC v15, OpenClaw's), one
/// section per group; «Mover a grupo» in each row's menu; renaming and deleting a group, in its
/// header's menu, only for an administrator (the gateway's `manage`). Nothing is kept by the app.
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
        let abierta = conv.vista?.id
        let agentes = conv.agentes
        let predeterminado = conv.vista?.default_agent
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                // The title never wraps nor gives way: «Nueva» is an icon (named for VoiceOver and
                // in its tooltip), so both fit the list's fixed width (260).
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
                .disabled(!conv.vivo || abierta == nil && (conv.vista?.entries.isEmpty ?? true)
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
            .padding(.horizontal, 6)
            ScrollView {
                LazyVStack(spacing: 2) {
                    if let aviso = conv.avisoLista(listo: agente.state.status?.phase == .ready) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            if aviso == .cargando {
                                Giro().frame(width: 12, height: 12).foregroundStyle(Color.huesoSuave)
                            } else if aviso == .fallida {
                                EstadoIcono(tono: .bad, tam: 12)
                            }
                            Text(Textos.avisoLista(aviso)).meta()
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .accessibilityElement(children: .combine)
                    }
                    let secciones = Conversacion.secciones(conv.lista, catalogo: conv.grupos)
                    ForEach(secciones) { seccion in
                        // One unnamed section is the list as it was: no header.
                        if secciones.count > 1 || seccion.grupo != nil {
                            encabezado(seccion.grupo)
                        }
                        ForEach(seccion.conversaciones, id: \.id) { c in
                            FilaConversacion(conversacion: c, abierta: c.id == abierta,
                                             primerMensaje: c.id == abierta ? conv.primerMensaje : nil) { conv.abrirAhora(c.id) }
                                .disabled(!conv.vivo)
                                .contextMenu { menuMover(c) }
                        }
                    }
                }
                .animation(.easeOut(duration: Medida.base), value: conv.lista.map(\.id))
            }
            .scrollIndicators(.automatic)
        }
        .padding(.horizontal, 12)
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

    /// A group's name over its conversations (or «Sin grupo»); its menu renames and deletes it.
    @ViewBuilder
    private func encabezado(_ grupo: String?) -> some View {
        let texto = Text(grupo ?? Textos.sinGrupo).font(Tipo.etiqueta).suave()
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.top, 12)
            .padding(.bottom, 2)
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

private struct FilaConversacion: View {
    let conversacion: WireSummary
    let abierta: Bool
    /// Names it while the gateway has no title (the open one only).
    let primerMensaje: String?
    let elegir: () -> Void
    @State private var hover = false

    var body: some View {
        let titulo = Textos.tituloConversacion(conversacion, primerMensaje: primerMensaje)
        Button(action: elegir) {
            VStack(alignment: .leading, spacing: 4) {
                Text(titulo)
                    .font(Tipo.texto(14, peso: 550))
                    .lineLimit(1)
                    .foregroundStyle(abierta || hover ? Color.hueso : Color.huesoSuave)
                if conversacion.running {
                    HStack(spacing: 6) {
                        Brasa(tam: 6)
                        Text("en marcha").meta()
                    }
                } else if !conversacion.private {
                    Text("De toda la casa").meta()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background {
                RoundedRectangle(cornerRadius: 10)
                    .fill(abierta ? Color.piedraAlta : hover ? Color.velo.opacity(0.5) : .clear)
            }
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: Medida.rapido), value: hover)
        .accessibilityLabel(titulo + (conversacion.running ? ", en marcha" : ""))
        .accessibilityAddTraits(abierta ? .isSelected : [])
    }
}
