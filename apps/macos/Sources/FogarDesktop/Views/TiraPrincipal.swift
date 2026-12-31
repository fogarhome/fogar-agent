import FogarWire
import SwiftUI

/// The main strip, always in sight: the app's places on top, Ajustes and the account at the foot.
/// Calendario joins when the app has its data.
struct TiraPrincipal: View {
    static let ancho: CGFloat = 76

    @Environment(AgentLink.self) private var link
    @Environment(Navegacion.self) private var nav
    @Environment(Bandeja.self) private var bandeja
    @Environment(Conversacion.self) private var conv

    var body: some View {
        let _ = cuerpo("TiraPrincipal")
        let estado = EstadoAgente(state: link.state)
        let marcha = conv.vivo && link.state.status?.phase == .ready
            && Trabajo.lista(conv.lista, corren: nil, piden: bandeja.pendientes, permite: bandeja.permite).contains { $0.estado == .marcha }
        VStack(spacing: 4) {
            ForEach(Seccion.barra.filter { Self.visible($0, link) }) { s in
                Button { nav.ir(s) } label: {
                    BotonTira(icono: s.icono, titulo: s.titulo, activo: nav.seccion == s,
                              cuenta: s == .conversacion ? bandeja.pendientes.count : 0,
                              marcha: s == .actividad && marcha)
                }
                .buttonStyle(.plain)
                .help(s.titulo + (s.atajo.map { " (⌘\($0.character))" } ?? ""))
                .accessibilityLabel(Self.leido(s, permisos: bandeja.pendientes.count, estado: estado, marcha: marcha))
                .accessibilityAddTraits(nav.seccion == s ? .isSelected : [])
            }
            Spacer(minLength: 0)
            Button { nav.ir(.ajustes) } label: {
                BotonTira(icono: Seccion.ajustes.icono, titulo: Seccion.ajustes.titulo, activo: nav.seccion == .ajustes,
                          fallo: estado.tono == .bad)
            }
            .buttonStyle(.plain)
            .help(estado.tono == .bad ? estado.texto : "Ajustes (⌘,)")
            .accessibilityLabel(Self.leido(.ajustes, permisos: 0, estado: estado))
            .accessibilityAddTraits(nav.seccion == .ajustes ? .isSelected : [])
            cuenta(estado)
        }
        .padding(.horizontal, 6)
        .padding(.top, 44) // clears the window's buttons
        .padding(.bottom, 12)
        .frame(width: Self.ancho)
        .frame(maxHeight: .infinity)
        .background(Color.noche)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Secciones")
    }

    /// Until the account says what it may do, everything but what needs its data.
    static func visible(_ s: Seccion, _ link: AgentLink) -> Bool {
        guard let permiso = s.permiso, let cuenta = link.state.status?.account else { return s != .casa }
        // shortcut: an agent that sends no permissions shows the chat, as always; drop with IPC v23.
        return cuenta.permissions.isEmpty ? s != .casa : link.puede(permiso)
    }

    static func leido(_ s: Seccion, permisos: Int, estado: EstadoAgente, marcha: Bool = false) -> String {
        switch s {
        case .conversacion where permisos > 0: "\(s.titulo), \(permisos == 1 ? "1 permiso pendiente" : "\(permisos) permisos pendientes")"
        case .actividad where marcha: "\(s.titulo), hay trabajos en marcha"
        case .ajustes where estado.tono == .bad: "\(s.titulo). \(estado.texto)"
        default: s.titulo
        }
    }

    /// Signed in: who, with «Cerrar sesión…». Not signed in (or no agent): «Entrar».
    @ViewBuilder
    private func cuenta(_ estado: EstadoAgente) -> some View {
        if let s = link.state.status, s.phase != .notPaired {
            Menu {
                Section("\(Textos.nombreCuenta(s)) · \(Textos.detalleCuenta(s))") {
                    Button("Cerrar sesión…") {
                        nav.abrirAjustes(.cuenta) { nav.pedirCierre = true }
                    }
                }
            } label: {
                BotonTira(icono: "person.crop.circle", titulo: Textos.nombreCuenta(s), activo: false)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .help("\(Textos.nombreCuenta(s)) · \(Textos.detalleCuenta(s))")
            .accessibilityLabel("Cuenta: \(Textos.nombreCuenta(s)), \(Textos.detalleCuenta(s))")
        } else {
            Button { nav.ir(.iniciarSesion) } label: {
                BotonTira(icono: "person.crop.circle", titulo: "Entrar", activo: nav.seccion == .iniciarSesion)
            }
            .buttonStyle(.plain)
            .help("Iniciar sesión")
            .accessibilityLabel("Iniciar sesión")
            .accessibilityAddTraits(nav.seccion == .iniciarSesion ? .isSelected : [])
        }
    }
}

/// An icon over its name. The mark on the icon: how many permissions wait, the ember of a job under
/// way, or the failure's arch.
private struct BotonTira: View {
    let icono: String
    let titulo: String
    let activo: Bool
    var cuenta = 0
    var fallo = false
    /// Fogar is working somewhere.
    var marcha = false
    @State private var hover = false

    var body: some View {
        let _ = cuerpo("BotonTira")
        VStack(spacing: 4) {
            Image(systemName: icono)
                .font(.system(size: 17, weight: .medium))
                .frame(width: 24, height: 20)
                .overlay(alignment: .topTrailing) { marca }
            Text(titulo).font(Tipo.texto(11, peso: 600)).lineLimit(1)
        }
        .foregroundStyle(activo || hover ? Color.hueso : Color.huesoSuave)
        .padding(.horizontal, 3)
        .frame(maxWidth: .infinity, minHeight: 50, maxHeight: 50)
        .background(RoundedRectangle(cornerRadius: Medida.radioNodo).fill(activo ? Color.veloAlto : hover ? Color.velo : .clear))
        // Selected is more than a fill: hover has one too.
        .overlay(alignment: .leading) {
            if activo { Capsule().fill(Color.hueso).frame(width: 3, height: 20) }
        }
        .contentShape(RoundedRectangle(cornerRadius: Medida.radioNodo))
        .onHover { hover = $0 }
    }

    @ViewBuilder
    private var marca: some View {
        if fallo {
            EstadoIcono(tono: .bad, tam: 11)
                .background(Circle().fill(Color.noche).padding(-2))
                .offset(x: 5, y: -3)
        } else if marcha {
            Circle().fill(Color.llama).frame(width: 9, height: 9)
                .background(Circle().fill(Color.noche).padding(-2))
                .offset(x: 3, y: -2)
        } else if cuenta > 0 {
            Text("\(cuenta)")
                .font(Tipo.texto(11, peso: 700)).monospacedDigit()
                .foregroundStyle(Color.sobreAccion)
                .padding(.horizontal, 4)
                .frame(minWidth: 16, minHeight: 16)
                .background(Capsule().fill(Color.hueso))
                .offset(x: 9, y: -6)
        }
    }
}

/// What the app knows of the agent, for the strip.
struct EstadoAgente {
    let state: AgentState

    var tono: Tono {
        switch state {
        case .live: .ok
        case .looking: .off
        default: .bad
        }
    }

    var texto: String {
        switch state {
        case .live: "Agente en marcha"
        case .looking: "Buscando al agente…"
        case .notRunning: "Agente parado"
        case .versionMismatch: "Agente de otra versión"
        case .refused: "Agente rechaza la app"
        case .noLiveStatus, .unintelligible: "Agente desactualizado"
        case .noVerificado: "Agente sin verificar"
        }
    }
}

/// Shows or hides the section's list (⌃⌘S). In the list's header, and in the page's when it is hidden.
struct BotonColumna: View {
    @Environment(Navegacion.self) private var nav

    var body: some View {
        let _ = cuerpo("BotonColumna")
        Button { nav.alternarLista() } label: { Label(Self.titulo(nav.lista), systemImage: "sidebar.left") }
            .buttonStyle(BotonIcono())
            .help("\(Self.titulo(nav.lista)) (⌃⌘S)")
    }

    static func titulo(_ visible: Bool) -> String { visible ? "Esconder la lista" : "Mostrar la lista" }
}

/// What waits in the whole window (a voice sounding, permissions, alerts): top right of any section.
struct PildorasVentana: View {
    /// Short of room: each with its icon and how many.
    var compacta = false
    @Environment(Conversacion.self) private var conv
    @Environment(Bandeja.self) private var bandeja
    @Environment(Avisos.self) private var avisos

    var body: some View {
        let _ = cuerpo("PildorasVentana")
        HStack(spacing: compacta ? 6 : 8) {
            // A reply the person asked to hear plays to the end wherever they go in the app:
            // the way to stop it is always in the window while it sounds.
            if conv.sonando { PararVoz(compacta: compacta) }
            // OpenClaw waits on an answer: in sight from any section, until the tray is empty.
            if !bandeja.pendientes.isEmpty || bandeja.mostrar { PildoraPermisos(compacta: compacta) }
            if avisos.disponible, !avisos.vacio || avisos.mostrar { PildoraAvisos(compacta: compacta) }
        }
        .fixedSize()
    }
}

extension EnvironmentValues {
    /// Over an image that fills the window.
    @Entry var sobreImagen = false
}

/// What the permissions and the notices open. Over an image, as dark as it is, a line says where it ends.
struct FondoPanel: ViewModifier {
    @Environment(\.sobreImagen) private var sobreImagen

    func body(content: Content) -> some View {
        content
            .overlay { if sobreImagen { RoundedRectangle(cornerRadius: Medida.radioNodo).strokeBorder(Color.bordeControl, lineWidth: 1).padding(4).allowsHitTesting(false) } }
            .background(Color.noche)
    }
}

/// «Parar la voz»: stops the reply's voice (any conversation, any section).
private struct PararVoz: View {
    let compacta: Bool
    @Environment(Conversacion.self) private var conv

    var body: some View {
        let _ = cuerpo("PararVoz")
        Button { conv.pararEscuchaAhora() } label: {
            if compacta { Image(systemName: "stop.fill") } else { Label("Parar la voz", systemImage: "stop.fill").labelStyle(.titleAndIcon) }
        }
        .buttonStyle(Pildora(pequena: true))
        .help("Parar la voz de la respuesta")
        .accessibilityLabel("Parar la voz de la respuesta")
    }
}
