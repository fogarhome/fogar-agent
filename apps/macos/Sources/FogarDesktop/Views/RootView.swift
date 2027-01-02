import FogarWire
import SwiftUI

/// The main window: the main strip (never hidden) and the selected section, on the room's green.
struct RootView: View {
    /// The band at the top, beside the window's buttons: the chat's title and what waits.
    static let cabecera: CGFloat = 52

    @Environment(AgentLink.self) private var link
    @Environment(Navegacion.self) private var nav
    @AppStorage("ultimoGateway") private var ultimo = ""

    var body: some View {
        let _ = cuerpo("RootView")
        HStack(spacing: 0) {
            TiraPrincipal()
            Rectangle().fill(Color.velo).frame(width: 1)
            Group {
                switch nav.seccion {
                // Each has its own header: its title shares the row with the pills.
                case .conversacion: ConversacionView()
                case .casa: CasaView()
                case .actividad: ActividadView()
                case .iniciarSesion:
                    // Its picture fills the window: the pills float on it.
                    IniciarSesionView().clipped().overlay(alignment: .top) { pildoras }
                case .ajustes: AjustesView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(FondoSala())
        }
        .modifier(BajoLaImagen())
        .overlay { ImagenEncima() }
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
                nav.saltar(.init(seccion: .iniciarSesion, apartado: nil, luego: {}))
            }
        }
        .onChange(of: link.state.status?.phase, initial: true) { saleDeIniciarSesion() }
        .onChange(of: link.state.status?.gateway?.address, initial: true) { _, a in if let a { ultimo = a } }
        .onChange(of: nav.seccion) { saleDeIniciarSesion() }
        .confirmationDialog(nav.cambiaClave ? "Se está cambiando una clave" : "Hay cambios sin guardar", isPresented: Binding(get: { nav.salto != nil }, set: { if !$0 { nav.quedarse() } }),
                            presenting: nav.salto) { s in
            Button(nav.cambiaClave ? "Salir sin verla" : "Salir sin guardar", role: .destructive) { nav.saltar(s) }
            Button("Seguir aquí", role: .cancel) {}
        } message: { _ in
            Text(nav.cambiaClave ? "La clave de antes puede no valer ya, y si sales ahora no verás la nueva: habría que cambiarla otra vez."
                : "Si sales ahora sin guardarlos, se pierden.")
        }
        // Announce a new headline, not every counter tick.
        .onChange(of: Textos.titular(link.state, retirado: link.accesoRetirado).titulo) { _, titulo in
            AccessibilityNotification.Announcement(titulo).post()
        }
    }

    private var pildoras: some View {
        PildorasVentana()
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity, minHeight: Self.cabecera, maxHeight: Self.cabecera, alignment: .trailing)
            .background(ArrastraVentana())
    }

    private func saleDeIniciarSesion() {
        if let s = Navegacion.salidaDeIniciarSesion(en: nav.seccion, fase: link.state.status?.phase) { nav.ir(s) }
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
