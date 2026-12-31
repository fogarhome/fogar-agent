import AppKit
import FogarWire
import SwiftUI

/// Fogar Desktop: the main window (main strip + sections; Ajustes opens in it, also with ⌘,,
/// one place only) and the menu bar quick view.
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
        // Here too: an alert comes forward with the menu bar item hidden or no window open.
        let av = Avisos(link: c, centro: CentroSistema.delSistema())
        l.alCambiarCuenta = { [weak conv, weak voc, weak d, weak av] in
            av?.olvidarCuenta()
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
        _avisos = State(initialValue: av)
    }

    /// Before anything is on screen, and from here, not from a view: with the window closed and the
    /// menu bar item hidden there is none that could open it.
    private func conectarVentana() {
        delegado.abridor = { openWindow(id: "main") }
        delegado.alSalir = {
            // Later: the question is still closing when it is answered.
            if nav.salir(deVerdad: {
                DispatchQueue.main.async {
                    // By default a dialog not yet gone would swallow this.
                    NSApp.windows.forEach { $0.preventsApplicationTerminationWhenModal = false }
                    NSApp.terminate(nil)
                }
            }) { return true }
            delegado.abrirVentana()
            NSApp.activate()
            return false
        }
        avisos.alMostrar = {
            delegado.abrirVentana()
            NSApp.activate()
        }
        avisos.alAbrir = { id in
            delegado.abrirVentana()
            NSApp.activate()
            nav.ir(.conversacion) { conversacion.abrirAhora(id) }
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
        .commands { FogarCommands(link: link, nav: nav, bandeja: bandeja, avisos: avisos, conv: conversacion) }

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
    case conversacion, casa, actividad, iniciarSesion, ajustes
    var id: Self { self }

    /// The strip's sections with their ⌘ key, in order (the sign-in screen has none: «Entrar»
    /// opens it). The one list the strip, the menu and `atajo` read.
    struct Atajo: Identifiable {
        let seccion: Seccion
        let tecla: KeyEquivalent
        var id: Seccion { seccion }
    }

    static let atajos: [Atajo] = [
        Atajo(seccion: .conversacion, tecla: "1"),
        Atajo(seccion: .casa, tecla: "2"),
        Atajo(seccion: .actividad, tecla: "3"),
    ]
    static let barra: [Seccion] = atajos.map(\.seccion)

    var titulo: String {
        switch self {
        case .conversacion: "Chats"
        case .casa: "Casa"
        case .actividad: "Actividad"
        case .iniciarSesion: "Iniciar sesión"
        case .ajustes: "Ajustes"
        }
    }

    var icono: String {
        switch self {
        case .conversacion: "bubble.left.and.bubble.right"
        case .casa: "house"
        case .actividad: "waveform.path.ecg"
        case .iniciarSesion: "person.crop.circle"
        case .ajustes: "gearshape"
        }
    }

    /// What the account needs to see it (`WireAccount.permissions`); `nil`, nothing.
    var permiso: String? {
        switch self {
        case .casa: "house.view"
        case .conversacion, .actividad: "chat"
        case .iniciarSesion, .ajustes: nil
        }
    }

    var atajo: KeyEquivalent? { Self.atajos.first { $0.seccion == self }?.tecla }
}

/// The selected section, shared by the window, the menus and the menu bar view. Restored at launch.
@Observable
final class Navegacion {
    private(set) var seccion: Seccion {
        didSet { UserDefaults.standard.set(seccion.rawValue, forKey: "seccion") }
    }

    /// The list beside a section (chats, the pages of Ajustes…); the main strip is never hidden. Restored at launch.
    var columna: Bool {
        didSet { UserDefaults.standard.set(columna, forKey: "columnaChats") }
    }

    /// An open document takes the room of the chats' list: it goes for now, the preference stays.
    var sinSitio = false { didSet { if !sinSitio { listaEncima = false } } }
    /// The list asked for meanwhile, over the chat.
    var listaEncima = false
    /// The document's part of what it shares with the chat. Kept, also at the next launch.
    var mitad: Double {
        didSet { UserDefaults.standard.set(mitad, forKey: "anchoVisor") }
    }

    /// Whether the section's list is on screen: only Chats has documents beside it.
    var lista: Bool { seccion == .conversacion && sinSitio ? listaEncima : columna }

    /// The button, the menu and ⌃⌘S.
    func alternarLista() {
        if seccion == .conversacion && sinSitio { listaEncima.toggle() } else { columna.toggle() }
    }

    /// «Cerrar sesión…» from the strip's account menu: Ajustes opens its own confirmation (and keeps
    /// its notice of how it went), then clears this. Not restored at launch.
    var pedirCierre = false

    /// The page of Ajustes. Restored at launch.
    private(set) var apartado: ApartadoAjustes {
        didSet { UserDefaults.standard.set(apartado.rawValue, forKey: "apartadoAjustes") }
    }

    struct Salto {
        let seccion: Seccion
        let apartado: ApartadoAjustes?
        /// What only makes sense once there (open that chat, ask to sign out).
        let luego: () -> Void
    }

    /// The jump that waits while the person is asked about what they have not saved.
    private(set) var salto: Salto?
    /// The pages on screen with something unsaved. By identity: a new page appears before the old one goes.
    /// True, a key is changing there: leaving loses the new one, and the old one may no longer work.
    @ObservationIgnored private var sinGuardar: [UUID: Bool] = [:]
    var cambiaClave: Bool { sinGuardar.values.contains(true) }

    /// The one way to another section or page of Ajustes. It asks first if the page would lose something.
    func ir(_ s: Seccion, _ a: ApartadoAjustes? = nil, luego: @escaping () -> Void = {}) {
        let nuevo = Salto(seccion: s, apartado: a, luego: luego)
        let sale = s != seccion || s == .ajustes && a != nil && a != apartado
        // Already there: the page stays, and so does what it has unsaved.
        if !sale { luego() } else if sinGuardar.isEmpty { saltar(nuevo) } else { salto = nuevo }
    }

    func abrirAjustes(_ a: ApartadoAjustes, luego: @escaping () -> Void = {}) { ir(.ajustes, a, luego: luego) }

    /// Without asking: «Salir sin guardar», or a session that is already gone.
    func saltar(_ s: Salto) {
        (salto, sinGuardar) = (nil, [:])
        if let a = s.apartado { apartado = a }
        seccion = s.seccion
        s.luego()
    }

    func quedarse() { salto = nil }

    /// Quitting is one more way out of a page. False: it waits for the answer, then `deVerdad`.
    func salir(deVerdad: @escaping () -> Void) -> Bool {
        if sinGuardar.isEmpty { return true }
        salto = Salto(seccion: seccion, apartado: nil, luego: deVerdad)
        return false
    }

    /// A page says whether it has something unsaved. Saved meanwhile, the jump no longer has to wait.
    func declarar(_ pagina: UUID, sinGuardar hay: Bool, cambiaClave: Bool = false) {
        sinGuardar[pagina] = hay ? cambiaClave : nil
        if sinGuardar.isEmpty, let salto { saltar(salto) }
    }

    init() {
        seccion = UserDefaults.standard.string(forKey: "seccion").flatMap(Seccion.init(rawValue:)) ?? .conversacion
        apartado = UserDefaults.standard.string(forKey: "apartadoAjustes").flatMap(ApartadoAjustes.init(rawValue:)) ?? .general
        columna = UserDefaults.standard.object(forKey: "columnaChats") as? Bool ?? true
        mitad = UserDefaults.standard.object(forKey: "anchoVisor") as? Double ?? 0.5
    }

    /// The account just went away: go where the person can sign in again. A revocation jumps
    /// from anywhere, Ajustes included; this app's own logout from Ajustes stays there, so its
    /// notice («el gateway no contestó…») remains on screen.
    static func irAIniciarSesion(antes: WirePhase?, despues: WirePhase?, en seccion: Seccion, retirado: Bool) -> Bool {
        guard despues == .notPaired, let antes, antes != .notPaired else { return false }
        return seccion != .ajustes || retirado
    }

    /// The sign-in screen is not a place of the strip: with a session already there (restored at
    /// launch, or just opened) the person goes to Chats, so the strip always marks one.
    static func salidaDeIniciarSesion(en seccion: Seccion, fase: WirePhase?) -> Seccion? {
        guard seccion == .iniciarSesion, let fase, fase != .notPaired else { return nil }
        return .conversacion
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
    let conv: Conversacion
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {}
        // Nothing to print; and ⌘⇧P (Ajustar página) opens the permissions instead.
        CommandGroup(replacing: .printItem) {}
        // ⌘, opens Ajustes in the main window: there is no separate Settings window.
        CommandGroup(replacing: .appSettings) {
            Button("Ajustes…") {
                nav.ir(.ajustes)
                openWindow(id: "main")
            }
            .keyboardShortcut(",", modifiers: .command)
        }
        CommandGroup(replacing: .saveItem) { GuardarArchivo(conv: conv, nav: nav) }
        CommandGroup(after: .textEditing) { BuscarEnArchivo(visor: conv.visor, nav: nav) }
        CommandGroup(before: .sidebar) {
            TamanoArchivo(visor: conv.visor, nav: nav)
            Divider()
            ForEach(Seccion.atajos) { a in
                Button(a.seccion.titulo) {
                    nav.ir(a.seccion)
                    openWindow(id: "main")
                }
                .keyboardShortcut(a.tecla, modifiers: .command)
                .disabled(!TiraPrincipal.visible(a.seccion, link))
            }
            Divider()
            Button(BotonColumna.titulo(nav.lista)) { nav.alternarLista() }
                .keyboardShortcut("s", modifiers: [.command, .control])
                .disabled(nav.seccion == .iniciarSesion)
            Button("Volver a llamar al agente") { link.retryNow() }
                .keyboardShortcut("r", modifiers: .command)
            Button("Permisos pendientes") {
                nav.ir(nav.seccion == .iniciarSesion ? .conversacion : nav.seccion)
                openWindow(id: "main")
                bandeja.mostrar = true
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(bandeja.items.isEmpty)
            if avisos.disponible {
                Button("Avisos y temporizadores") {
                    nav.ir(nav.seccion == .iniciarSesion ? .conversacion : nav.seccion)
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

// The open file's commands, each a view of its own: what one reads does not build the others again.

private struct GuardarArchivo: View {
    let conv: Conversacion
    let nav: Navegacion

    var body: some View {
        Button("Guardar archivo…") { if let a = conv.visor.actual { conv.guardarAhora(a) } }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(nav.seccion != .conversacion || !conv.visor.puedeGuardar)
    }
}

private struct BuscarEnArchivo: View {
    let visor: Visor
    let nav: Navegacion

    var body: some View {
        let nada = nav.seccion != .conversacion || visor.abierto?.seBusca != true
        Button("Buscar en el archivo…") { visor.mando.empezarBusqueda() }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(nada)
        Button("Resultado siguiente") { visor.mando.resultado(1) }
            .keyboardShortcut("g", modifiers: .command)
            .disabled(nada || visor.mando.busqueda == nil)
        Button("Resultado anterior") { visor.mando.resultado(-1) }
            .keyboardShortcut("g", modifiers: [.command, .shift])
            .disabled(nada || visor.mando.busqueda == nil)
    }
}

private struct TamanoArchivo: View {
    let visor: Visor
    let nav: Navegacion

    var body: some View {
        let nada = nav.seccion != .conversacion || visor.abierto?.seVe != true
        Button("Ampliar el archivo") { visor.mando.lienzo?.tamano(.mas) }
            .keyboardShortcut("+", modifiers: .command)
            .disabled(nada)
        Button("Reducir el archivo") { visor.mando.lienzo?.tamano(.menos) }
            .keyboardShortcut("-", modifiers: .command)
            .disabled(nada)
        Button("Ajustar el archivo") { visor.mando.lienzo?.tamano(.ajustado) }
            .keyboardShortcut("0", modifiers: .command)
            .disabled(nada)
    }
}
