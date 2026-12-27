import AppKit
import FogarWire
import SwiftUI

/// Fogar Desktop: the main window (sidebar + sections; Ajustes opens in it with ⌘, from the account
/// menu, one place only) and the menu bar quick view.
/// One `AgentLink` for all of them: one subscription to the agent, no polling. One
/// `ConversationLink` too, alive as long as the app (the menu bar icon): closing the window does
/// not end the conversation, and my own turns are still confirmed visible (the icon says «hablando»).
@main
struct FogarDesktopApp: App {
    @NSApplicationDelegateAdaptor(DelegadoApp.self) private var delegado
    @Environment(\.openWindow) private var openWindow
    @State private var link: AgentLink
    @State private var conversacion: Conversacion
    /// The person's vocabulary (the learned notice and «Mi vocabulario»), on the same connection.
    @State private var vocabulario: Vocabulario
    @State private var bandeja: Bandeja
    /// Timers, reminders and their alerts, with the floating panel.
    @State private var avisos: Avisos
    @State private var nav = Navegacion()
    /// The agent's LaunchAgent (registered once at first launch; S2 PR 6).
    @State private var servicio = ServicioAgente()
    @AppStorage("apariencia") private var apariencia = Apariencia.sistema
    /// Dictation from any app (S10): off until the person turns it on in Ajustes › Voz.
    @State private var dictado: DictadoSistema

    init() {
        Tipo.registrar()
        let l = AgentLink()
        l.start()
        _link = State(initialValue: l)
        let c = ConversationLink()
        c.start()
        let conv = Conversacion(link: c)
        let voc = Vocabulario(link: c)
        // Started here, not from a view: a hidden menu bar item must not leave the key deaf.
        let d = DictadoSistema()
        l.alCambiarCuenta = { [weak conv, weak voc, weak d] in
            conv?.olvidarCuenta()
            voc?.olvidarCuenta()
            d?.olvidarRecientes()
        }
        // ⌘. (and Esc / Return in a take) handled by the app itself, not by a button (#33).
        conv.escucharTeclado()
        d.arrancar()
        _dictado = State(initialValue: d)
        _conversacion = State(initialValue: conv)
        _vocabulario = State(initialValue: voc)
        _bandeja = State(initialValue: Bandeja(link: c))
        // Here too: an alert comes forward with the menu bar item hidden or no window open.
        _avisos = State(initialValue: Avisos(link: c))
    }

    /// Before anything is on screen, and from here, not from a view: with the window closed and the
    /// menu bar item hidden there is none that could open it.
    private func conectarVentana() {
        delegado.abridor = { openWindow(id: "main") }
        avisos.alAbrir = { id in
            nav.seccion = .conversacion
            delegado.abrirVentana()
            NSApp.activate()
            conversacion.abrirAhora(id)
        }
    }

    var body: some Scene {
        let _ = conectarVentana()
        Window("Fogar", id: "main") {
            if delegado.sinVentana {
                Color.clear // Opened for an alert: the delegate closes it.
            } else {
                RootView()
                    .environment(link)
                    .environment(conversacion)
                    .environment(vocabulario)
                    .environment(nav)
                    .environment(servicio)
                    .environment(bandeja)
                    .environment(avisos)
                    .environment(dictado)
            }
        }
        .sinAbrirAlLanzar(DelegadoApp.soloAviso(CommandLine.arguments))
        .defaultSize(width: 1100, height: 740)
        .windowStyle(.hiddenTitleBar)
        .commands { FogarCommands(link: link, nav: nav, bandeja: bandeja, avisos: avisos) }

        MenuBarExtra {
            MenuBarView()
                .environment(link)
                .environment(conversacion)
                .environment(nav)
                .environment(bandeja)
                .environment(avisos)
                .environment(dictado)
        } label: {
            // The label lives as long as the app: it applies the appearance to every window,
            // the menu bar panel included (preferredColorScheme does not reach that panel).
            MenuBarIcono(modo: IconoModo(link.state, conversacion, avisos), titular: Textos.titular(link.state, retirado: link.accesoRetirado).titulo,
                         permisos: bandeja.pendientes.count, avisos: avisos.alertas.count)
                // Every new request is heard, wherever the person is (the label lives with the app).
                .onChange(of: bandeja.items.map(\.id)) {
                    for a in bandeja.porAnunciar() {
                        AccessibilityNotification.Announcement("Fogar pide permiso: \(a.title)").post()
                    }
                }
                .onChange(of: apariencia, initial: true) { _, a in NSApp.appearance = a.nsAppearance }
                // The agent came back: the conversation connects at once, not at its next backoff.
                .onChange(of: link.state.status != nil) { _, vivo in
                    guard vivo else { return }
                    conversacion.link.retryNow()
                    dictado.arrancar() // And the next dictation's connection, which went with the old agent.
                }
                // First launch: register the agent with launchd; then keep its state current.
                .task { await servicio.arrancar() }
        }
        .menuBarExtraStyle(.window)
    }
}

/// `iniciarSesion` and `ajustes` are screens at the foot of the main strip, not places of the
/// app; Ajustes is also ⌘,, the macOS convention. The strip and the ⌘ shortcuts list `barra`.
enum Seccion: String, CaseIterable, Identifiable {
    case conversacion, estado, iniciarSesion, ajustes
    var id: Self { self }

    /// The sidebar's sections with their ⌘ key, in order (the sign-in screen has none: the
    /// account block opens it). The one list the sidebar, the menu and `atajo` read.
    struct Atajo: Identifiable {
        let seccion: Seccion
        let tecla: KeyEquivalent
        var id: Seccion { seccion }
    }

    static let atajos: [Atajo] = [
        Atajo(seccion: .conversacion, tecla: "1"),
        Atajo(seccion: .estado, tecla: "2"),
    ]
    static let barra: [Seccion] = atajos.map(\.seccion)

    var titulo: String {
        switch self {
        case .conversacion: "Chats"
        case .estado: "Estado"
        case .iniciarSesion: "Iniciar sesión"
        case .ajustes: "Ajustes"
        }
    }

    var icono: String {
        switch self {
        case .conversacion: "bubble.left.and.bubble.right"
        case .estado: "point.3.connected.trianglepath.dotted"
        case .iniciarSesion: "person.crop.circle"
        case .ajustes: "gearshape"
        }
    }

    var atajo: KeyEquivalent? { Self.atajos.first { $0.seccion == self }?.tecla }
}

/// The selected section, shared by the window, the menus and the menu bar view. Restored at launch.
@Observable
final class Navegacion {
    var seccion: Seccion {
        didSet { UserDefaults.standard.set(seccion.rawValue, forKey: "seccion") }
    }

    /// The chat list beside the chat; the main strip is never hidden. Restored at launch.
    var columna: Bool {
        didSet { UserDefaults.standard.set(columna, forKey: "columnaChats") }
    }

    /// «Cerrar sesión…» from the account block: Ajustes opens its own confirmation (and keeps
    /// its notice of how it went), then clears this. Not restored at launch.
    var pedirCierre = false

    /// The learned notice's link: Ajustes opens «Mi vocabulario», then clears this. Not restored
    /// at launch.
    var verVocabulario = false

    /// «Ir a Ajustes» from a sentence about the account: Ajustes opens Cuenta (without asking to
    /// sign out), then clears this.
    var verCuenta = false

    /// The menu bar's «Activar el dictado…»: Ajustes opens Voz, then clears this.
    var verVoz = false

    init() {
        seccion = UserDefaults.standard.string(forKey: "seccion").flatMap(Seccion.init(rawValue:)) ?? .estado
        columna = UserDefaults.standard.object(forKey: "columnaChats") as? Bool ?? true
    }

    /// The account just went away: go where the person can sign in again. A revocation jumps
    /// from anywhere, Ajustes included; this app's own logout from Ajustes stays there, so its
    /// notice («el gateway no contestó…») remains on screen.
    static func irAIniciarSesion(antes: WirePhase?, despues: WirePhase?, en seccion: Seccion, retirado: Bool) -> Bool {
        guard despues == .notPaired, let antes, antes != .notPaired else { return false }
        return seccion != .ajustes || retirado
    }

    /// The sign-in screen is not a row of the sidebar: with a session already there (restored at
    /// launch, or just opened) the person goes to Estado, so the bar always marks a row.
    static func salidaDeIniciarSesion(en seccion: Seccion, fase: WirePhase?) -> Seccion? {
        guard seccion == .iniciarSesion, let fase, fase != .notPaired else { return nil }
        return .estado
    }
}

enum Apariencia: String, CaseIterable, Identifiable {
    case sistema, oscura, clara
    var id: Self { self }
    var nsAppearance: NSAppearance? {
        switch self {
        case .sistema: nil
        case .oscura: NSAppearance(named: .darkAqua)
        case .clara: NSAppearance(named: .aqua)
        }
    }

    var titulo: String {
        switch self {
        case .sistema: "Automática"
        case .oscura: "Oscura"
        case .clara: "Clara"
        }
    }
}

struct FogarCommands: Commands {
    let link: AgentLink
    let nav: Navegacion
    let bandeja: Bandeja
    let avisos: Avisos
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {}
        // Nothing to print; and ⌘⇧P (Ajustar página) opens the permissions instead.
        CommandGroup(replacing: .printItem) {}
        // ⌘, opens Ajustes in the main window: there is no separate Settings window.
        CommandGroup(replacing: .appSettings) {
            Button("Ajustes…") {
                nav.seccion = .ajustes
                openWindow(id: "main")
            }
            .keyboardShortcut(",", modifiers: .command)
        }
        CommandGroup(before: .sidebar) {
            ForEach(Seccion.atajos) { a in
                Button(a.seccion.titulo) {
                    nav.seccion = a.seccion
                    openWindow(id: "main")
                }
                .keyboardShortcut(a.tecla, modifiers: .command)
            }
            Divider()
            Button(BotonColumna.titulo(nav.columna)) { nav.columna.toggle() }
                .keyboardShortcut("s", modifiers: [.command, .control])
                .disabled(nav.seccion != .conversacion)
            Button("Volver a llamar al agente") { link.retryNow() }
                .keyboardShortcut("r", modifiers: .command)
            Button("Permisos pendientes") {
                nav.seccion = nav.seccion == .iniciarSesion ? .estado : nav.seccion
                openWindow(id: "main")
                bandeja.mostrar = true
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(bandeja.items.isEmpty)
            if avisos.disponible {
                Button("Avisos y temporizadores") {
                    nav.seccion = nav.seccion == .iniciarSesion ? .estado : nav.seccion
                    openWindow(id: "main")
                    avisos.mostrar = true
                }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(avisos.vacio)
                // The panel never takes the keyboard by itself.
                Button("Ir al aviso en pantalla") { avisos.enfocar() }
                    .keyboardShortcut("a", modifiers: [.command, .control])
                    .disabled(!avisos.abierto)
            }
            Divider()
        }
    }
}
