import FogarWire
import SwiftUI

/// The main window: the dashboard's sidebar (BarraLateral) and the selected section on the night.
struct RootView: View {
    @Environment(AgentLink.self) private var link
    @Environment(Conversacion.self) private var conv
    @Environment(Navegacion.self) private var nav
    @Environment(Bandeja.self) private var bandeja
    @Environment(Avisos.self) private var avisos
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
                if avisos.disponible, !avisos.alertas.isEmpty || avisos.mostrar {
                    ToolbarItem(placement: .primaryAction) { PildoraAvisos() }
                }
            }
        }
        .frame(minWidth: 940, minHeight: 620)
        .background(Color.noche)
        .tint(.hueso)
        .vigilaVisibilidad()
        // In the Dock only while there is a window (minimised counts); closed, the app lives in the
        // menu bar and the shortcuts go on.
        .onAppear {
            guard NSApp.activationPolicy() == .accessory else { return }
            NSApp.setActivationPolicy(.regular)
            // On the next turn: activated in the same one, the app's menus may stay dead.
            DispatchQueue.main.async { NSApp.activate() }
        }
        .onDisappear { NSApp.setActivationPolicy(.accessory) }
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
        // A native sidebar list: selection, arrows, focus and VoiceOver are the system's, in the
        // app's accent (AccentColor). Ajustes and Iniciar sesión are not rows: nothing selected then.
        List(selection: Binding(get: { Seccion.barra.contains(seleccion) ? seleccion : nil },
                                set: { if let s = $0 { seleccion = s } })) {
            ForEach(Seccion.barra) { s in
                Label(s.titulo, systemImage: s.icono)
                    .font(Tipo.texto(15, peso: 550))
                    .tag(s)
                    .help(s.atajo.map { "\(s.titulo) (⌘\(String($0.character)))" } ?? s.titulo)
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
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

    /// Not a list row: piedra alta when its screen is open, a veil on hover.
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
