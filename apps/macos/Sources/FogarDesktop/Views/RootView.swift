import FogarWire
import SwiftUI

/// The main window: the main strip (never hidden) and the selected section, on the room's green.
struct RootView: View {
    /// The band at the top, beside the window's buttons: the chat's title and what waits.
    static let cabecera: CGFloat = 52

    @Environment(AgentLink.self) private var link
    @Environment(Navegacion.self) private var nav

    var body: some View {
        HStack(spacing: 0) {
            TiraPrincipal()
            Rectangle().fill(Color.velo).frame(width: 1)
            Group {
                switch nav.seccion {
                // It has its own header: the chat's title shares the row with the pills.
                case .conversacion: ConversacionView()
                case .estado: conPildoras(EstadoView())
                case .iniciarSesion:
                    // Its picture fills the window: the pills float on it.
                    IniciarSesionView().clipped().overlay(alignment: .top) { pildoras }
                case .ajustes: conPildoras(AjustesView())
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(FondoSala())
        }
        // No toolbar: its height would come and go with the pills and push the content.
        .ignoresSafeArea(.container, edges: .top)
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

    private func conPildoras(_ seccion: some View) -> some View {
        // A row of their own, not an inset: scrolled text never passes under them.
        VStack(spacing: 0) {
            pildoras
            seccion.frame(maxHeight: .infinity).clipped()
        }
    }

    private var pildoras: some View {
        PildorasVentana()
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity, minHeight: Self.cabecera, maxHeight: Self.cabecera, alignment: .trailing)
            .background(ArrastraVentana())
    }

    private func saleDeIniciarSesion() {
        if let s = Navegacion.salidaDeIniciarSesion(en: nav.seccion, fase: link.state.status?.phase) { nav.seccion = s }
    }
}

/// Moves the window from the top band, which is taller than the system's title bar.
struct ArrastraVentana: NSViewRepresentable {
    final class Vista: NSView {
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }

    func makeNSView(context: Context) -> Vista { Vista() }
    func updateNSView(_ v: Vista, context: Context) {}
}
