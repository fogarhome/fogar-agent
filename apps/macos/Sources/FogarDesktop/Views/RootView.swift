import FogarWire
import SwiftUI

/// The main window: the dashboard's sidebar (BarraLateral) and the selected section on the night.
struct RootView: View {
    @Environment(AgentLink.self) private var link
    @Environment(Conversacion.self) private var conv
    @Environment(Navegacion.self) private var nav
    @Environment(Bandeja.self) private var bandeja
    @State private var columnas = NavigationSplitViewVisibility.all

    var body: some View {
        @Bindable var nav = nav
        NavigationSplitView(columnVisibility: $columnas) {
            BarraLateral(seleccion: $nav.seccion)
                .navigationSplitViewColumnWidth(min: 200, ideal: 232, max: 280)
        } detail: {
            ZStack {
                Color.noche.ignoresSafeArea()
                switch nav.seccion {
                case .conversacion: ConversacionView()
                case .estado: EstadoView()
                case .iniciarSesion: IniciarSesionView()
                case .ajustes: AjustesView()
                }
            }
            // Adaptive layout: the detail takes every point the split view gives it, so hiding the
            // sidebar widens the section instead of leaving an empty band on the right.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(BarraSinFondo())
            // A reply the person asked to hear plays to the end wherever they go in the app:
            // the way to stop it is always in the window's toolbar while it sounds.
            .toolbar {
                if conv.sonando {
                    ToolbarItem(placement: .primaryAction) { PararVoz() }
                }
                // OpenClaw waits on an answer: in sight from any section, until the tray is empty.
                if !bandeja.pendientes.isEmpty || bandeja.mostrar {
                    ToolbarItem(placement: .primaryAction) { PildoraPermisos() }
                }
            }
        }
        .frame(minWidth: 940, minHeight: 620)
        .background(Color.noche)
        .tint(.hueso)
        .vigilaVisibilidad()
        .onChange(of: link.state.status?.phase) { old, new in
            if Navegacion.irAIniciarSesion(antes: old, despues: new, en: nav.seccion, retirado: link.accesoRetirado) {
                nav.seccion = .iniciarSesion
            }
        }
        .onChange(of: link.state.status?.phase, initial: true) { saleDeIniciarSesion() }
        .onChange(of: nav.seccion) { saleDeIniciarSesion() }
        // Announce a new headline, not every counter tick.
        .onChange(of: Textos.titular(link.state, retirado: link.accesoRetirado).titulo) { _, titulo in
            AccessibilityNotification.Announcement(titulo).post()
        }
    }

    private func saleDeIniciarSesion() {
        if let s = Navegacion.salidaDeIniciarSesion(en: nav.seccion, fase: link.state.status?.phase) { nav.seccion = s }
    }
}

/// «Sonando la respuesta · Parar»: stops the reply's voice (any conversation, any section).
private struct PararVoz: View {
    @Environment(Conversacion.self) private var conv

    var body: some View {
        Button { conv.pararEscuchaAhora() } label: {
            Label("Sonando la respuesta · Parar", systemImage: "stop.fill")
                .labelStyle(.titleAndIcon)
        }
        .buttonStyle(Pildora(pequena: true))
        .help("Parar la voz de la respuesta")
        .accessibilityLabel("Parar la voz de la respuesta")
    }
}

/// BarraLateral: the word, the sections, and at the foot the account (and the agent's state).
struct BarraLateral: View {
    @Binding var seleccion: Seccion
    @Environment(AgentLink.self) private var link

    var body: some View {
        // Drawn like BarraLateral.vue: the selected section sits on piedra alta. A native List would
        // paint the selection in the person's system accent colour, which is not Fogar's.
        VStack(spacing: 2) {
            ForEach(Seccion.barra) { s in
                FilaSeccion(seccion: s, activa: s == seleccion) { seleccion = s }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .frame(maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Secciones")
        .safeAreaInset(edge: .top, spacing: 18) {
            HStack(alignment: .center, spacing: 8) {
                LineaViva(pose: .rest, etiqueta: "Fogar", quieta: true)
                    .frame(width: 74)
                Text("Desktop").meta()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.top, 4)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Fogar Desktop")
        }
        .safeAreaInset(edge: .bottom) {
            BloqueCuenta(activo: seleccion == .iniciarSesion || seleccion == .ajustes) { seleccion = $0 }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
        }
    }
}

private struct FilaSeccion: View {
    let seccion: Seccion
    let activa: Bool
    let elegir: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: elegir) {
            HStack(spacing: 12) {
                Image(systemName: seccion.icono)
                    .font(.system(size: 14, weight: .regular))
                    .frame(width: 18)
                Text(seccion.titulo).font(Tipo.texto(15, peso: 550))
                Spacer(minLength: 0)
            }
            .foregroundStyle(activa || hover ? Color.hueso : Color.huesoSuave)
            .padding(.horizontal, 10)
            .frame(height: 36)
            .background {
                RoundedRectangle(cornerRadius: 10)
                    .fill(activa ? Color.piedraAlta : hover ? Color.velo.opacity(0.5) : .clear)
            }
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: Medida.rapido), value: hover)
        .accessibilityAddTraits(activa ? .isSelected : [])
        .help(seccion.atajo.map { "\(seccion.titulo) (⌘\(String($0.character)))" } ?? seccion.titulo)
    }
}

/// The foot of the sidebar, like Linear, Slack or the web panel. Signed in: who, the home and the
/// role, with the agent's state as its icon; a click opens Ajustes and «Cerrar sesión…». Not
/// signed in (or no agent): «Iniciar sesión», which opens that screen.
private struct BloqueCuenta: View {
    let activo: Bool
    let ir: (Seccion) -> Void
    @Environment(AgentLink.self) private var link
    @Environment(Navegacion.self) private var nav
    @State private var hover = false

    var body: some View {
        let estado = EstadoAgente(state: link.state)
        if let s = link.state.status, s.phase != .notPaired {
            Menu {
                Button("Ajustes…") { ir(.ajustes) }
                    .keyboardShortcut(",", modifiers: .command)
                Divider()
                Button("Cerrar sesión…") {
                    nav.pedirCierre = true
                    ir(.ajustes)
                }
            } label: {
                fila(icono: "person.crop.circle.fill", titulo: Textos.nombreCuenta(s),
                     detalle: Textos.detalleCuenta(s), estado: estado, menu: true)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .accessibilityLabel("Cuenta: \(Textos.nombreCuenta(s)), \(Textos.detalleCuenta(s)). \(estado.texto)")
            .accessibilityHint("Abre Ajustes y Cerrar sesión")
            .help(estado.texto)
        } else {
            Button { ir(.iniciarSesion) } label: {
                fila(icono: "person.crop.circle", titulo: "Iniciar sesión",
                     detalle: link.state.status == nil ? estado.texto : "con tu cuenta de Fogar", estado: estado, menu: false)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Iniciar sesión. \(estado.texto)")
            .accessibilityAddTraits(activo ? .isSelected : [])
            .help(estado.texto)
        }
    }

    /// Drawn like FilaSeccion: piedra alta when its screen is open, a veil on hover.
    private func fila(icono: String, titulo: String, detalle: String, estado: EstadoAgente, menu: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icono)
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(Color.huesoSuave)
                .frame(width: 28, height: 28)
                // Only a failure has a mark (status-marks); the state's words are in the label and tooltip.
                .overlay(alignment: .bottomTrailing) {
                    if estado.tono == .bad {
                        EstadoIcono(tono: .bad, tam: 11)
                            .background(Circle().fill(Color.noche).padding(-2))
                            .offset(x: 3, y: 3)
                    }
                }
            VStack(alignment: .leading, spacing: 1) {
                Text(titulo).font(Tipo.texto(14, peso: 600)).foregroundStyle(Color.hueso).lineLimit(1)
                Text(detalle).font(Tipo.texto(12, peso: 500)).foregroundStyle(Color.huesoTenue).lineLimit(1)
            }
            Spacer(minLength: 0)
            if menu {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.huesoTenue)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 48)
        .background {
            RoundedRectangle(cornerRadius: 10)
                .fill(activo ? Color.piedraAlta : hover ? Color.velo.opacity(0.5) : .clear)
        }
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .onHover { hover = $0 }
        .animation(.easeOut(duration: Medida.rapido), value: hover)
    }
}

/// What the app knows of the agent, in the account block (formerly the sidebar's foot).
private struct EstadoAgente {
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

/// The title bar keeps no band of its own: the night (and the living background) runs under it,
/// like the dashboard, which has no top bar at all.
private struct BarraSinFondo: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15, *) {
            content.toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            content.toolbarBackground(.hidden, for: .windowToolbar)
        }
    }
}
