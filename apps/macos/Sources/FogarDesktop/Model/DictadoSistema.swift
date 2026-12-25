import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Dictation from any app (spec S10): the person's shortcuts, one for each way to dictate
/// (`ModoDictado`), the take in the agent (`TomaSistema`), the floating panel and the paste
/// (`Pegado`). Off until the person turns it on in Ajustes › Voz.
///
/// Energy: at rest the combinations are system hot keys (nothing awake) and only a modifier key
/// alone (🌐 Fn) installs a `flagsChanged` monitor; the `keyDown` one exists only during its take.
/// Only key codes and modifier flags are read, never the characters typed.
@Observable
final class DictadoSistema {
    static let claveEncendido = "dictadoSistema"
    static let claveAtajos = "atajosDictado"
    static let claveSilencio = "silencioDictado"
    /// What the person can choose, in ms (the agent takes 1000–3000).
    static let silencios: [UInt16] = [1000, 1500, 2000, 3000]
    static let teclaEscape: UInt16 = 53
    /// NX_SUBTYPE_AUX_CONTROL_BUTTONS: brightness, volume… (Fn + F1 with standard F-keys).
    static let subtipoTeclasMedios: Int16 = 8

    enum Fase: Equatable {
        case reposo
        case grabando(ModoDictado)
        case transcribiendo
        /// Shown for a moment; the next dictation replaces it.
        /// `dicho`: the words themselves, when nobody knows if they were written.
        case aviso(String, fallo: Bool = false, dicho: String? = nil)
    }

    /// What the panel shows (`reposo` = hidden).
    private(set) var fase = Fase.reposo
    /// Something of it shows: a lone key pressed for something else never gets here.
    private(set) var visible = false
    /// The microphone is open (before that, the line is flat).
    private(set) var abierta = false
    /// The latest voice level; the panel's line reads it on every frame.
    private(set) var nivel: UInt8 = 0
    private(set) var encendido: Bool
    /// The silence that ends `hastaCallar`, in ms.
    private(set) var silencio: UInt16
    /// A way without a shortcut is not in it.
    private(set) var atajos: [ModoDictado: AtajoDictado]
    /// Shortcuts the system did not take.
    private(set) var rechazados: Set<ModoDictado> = []
    /// Accessibility: pasting, and hearing a modifier key alone in other apps, need it.
    private(set) var confiada = false
    /// The way whose new shortcut is being read, and why the last one tried was refused.
    private(set) var leyendo: ModoDictado?
    private(set) var problema: String?
    /// The latest dictations, newest first, for the menu bar. Only in memory, and never one that
    /// started or ended in a password field.
    private(set) var recientes: [Dicho] = []
    struct Dicho: Identifiable, Equatable { let id = UUID(); let texto: String }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var gesto = GestoDictado()
    @ObservationIgnored private var grabador = GrabadorAtajo()
    /// A lone key just read for a tap mode: the same one again makes it two taps.
    @ObservationIgnored private var unToque: (atajo: AtajoDictado, plazo: Task<Void, Never>)?
    @ObservationIgnored private let teclas = TeclasGlobales()
    @ObservationIgnored private var activo = false
    /// The take in the agent, from the press until its text or its failure.
    @ObservationIgnored private var toma: TomaSistema?
    /// It waits to see if a lone key is held: nothing is open yet.
    @ObservationIgnored private var enEspera = false
    /// Where the last one was pasted and the keys pressed until then: with nothing typed or clicked
    /// since, the next one goes right after it. `propias`: the presses of this one's own shortcut.
    @ObservationIgnored private var ultimo: (app: pid_t, pulsaciones: UInt32)?
    @ObservationIgnored private var propias: UInt32 = 0
    /// It started in a password field: never shown.
    @ObservationIgnored private var secreto = false
    /// The keys pressed when a lone key was released.
    @ObservationIgnored private var pulsacionesAlSoltar: UInt32 = 0
    /// The app in front when it started: the only one the text is pasted in.
    @ObservationIgnored private var destino: pid_t?
    /// The take that is waiting for the person's answer about the microphone, if any.
    @ObservationIgnored private weak var pidiendoMicro: TomaSistema?
    @ObservationIgnored private let reserva: ReservaToma
    @ObservationIgnored private let entregar: (String, pid_t?, Bool, Bool) -> Pegado.Resultado
    @ObservationIgnored private var suelta = TeclaSuelta()
    @ObservationIgnored private var monitoresSueltas: [Any] = []
    @ObservationIgnored private var monitoresTeclas: [Any] = []
    @ObservationIgnored private var monitorLectura: Any?
    @ObservationIgnored private var observadores: [NSObjectProtocol] = []
    @ObservationIgnored private var fin: Task<Void, Never>?
    /// Off in the tests: they must not draw over whoever is using the Mac, nor take their Esc.
    @ObservationIgnored private let enPantalla: Bool
    @ObservationIgnored private lazy var panel = enPantalla ? PanelDictado(modelo: self) : nil

    init(defaults: UserDefaults = .standard, enPantalla: Bool = true, reserva: ReservaToma = ReservaToma(),
         entregar: @escaping (String, pid_t?, Bool, Bool) -> Pegado.Resultado = { Pegado.entregar($0, en: $1, seguido: $2, pegar: $3) }) {
        self.defaults = defaults
        self.enPantalla = enPantalla
        self.reserva = reserva
        self.entregar = entregar
        encendido = defaults.bool(forKey: Self.claveEncendido)
        let s = UInt16(clamping: defaults.integer(forKey: Self.claveSilencio))
        silencio = Self.silencios.contains(s) ? s : 1500
        atajos = defaults.data(forKey: Self.claveAtajos)
            .flatMap { try? JSONDecoder().decode([ModoDictado: AtajoDictado].self, from: $0) }
            .map(AtajoDictado.validos) ?? AtajoDictado.porDefecto
        teclas.alPulsar = { [weak self] id, baja in self?.global(id, baja) }
    }

    var haySueltas: Bool { atajos.values.contains(where: \.esSuelta) }
    /// macOS does something of its own with 🌐 («Pulsar 🌐 para»; 0 = nothing). Read again
    /// whenever the app becomes active, back from System Settings.
    private(set) var fnOcupada = false

    /// At launch, and again whenever the app becomes active: the grant may have arrived (global
    /// monitors installed while untrusted may stay deaf, so they are installed again).
    func arrancar() {
        if observadores.isEmpty { observar() }
        guard encendido else {
            apagar()
            reserva.desactivar()
            return
        }
        reserva.activar()
        guard leyendo == nil else { return }
        fnOcupada = atajos.values.contains { $0.deUnToque == .fn }
            && UserDefaults(suiteName: "com.apple.HIToolbox")?.object(forKey: "AppleFnUsageType") as? Int != 0
        let ahora = AXIsProcessTrusted()
        // A take is not thrown away for it: the next activation looks again.
        guard !activo || (ahora != confiada && toma == nil) else { return }
        apagar()
        activo = true
        confiada = ahora
        rechazados = []
        for (i, m) in ModoDictado.allCases.enumerated() {
            guard let a = atajos[m], !a.esSuelta else { continue }
            if !teclas.registrar(UInt32(i), a) { rechazados.insert(m) }
        }
        guard haySueltas else { return }
        monitoresSueltas = Self.monitorear(.flagsChanged) { [weak self] e in
            self?.modificadoras(e)
            return false
        }
    }

    /// The switch in Ajustes: the system asks for Accessibility here, never at launch.
    func encender(_ on: Bool) {
        encendido = on
        defaults.set(on, forKey: Self.claveEncendido)
        arrancar()
        if on && !confiada {
            // The literal is kAXTrustedCheckOptionPrompt (a C global Swift 6 will not read here).
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
    }

    func esperarSilencio(_ ms: UInt16) {
        guard Self.silencios.contains(ms) else { return }
        silencio = ms
        defaults.set(Int(ms), forKey: Self.claveSilencio)
    }

    private func apagar() {
        cerrar()
        teclas.quitarTodas()
        monitoresSueltas.forEach(NSEvent.removeMonitor)
        monitoresSueltas = []
        soltarSuelta()
        gesto = GestoDictado()
        activo = false
    }

    private func observar() {
        let app = NotificationCenter.default
        let ws = NSWorkspace.shared.notificationCenter
        observadores = [
            app.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.arrancar() }
            },
            // The shortcuts are off while one is read: never leave them so behind the person's back.
            app.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.dejarDeLeer() }
            },
        ] + [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
             NSWorkspace.sessionDidResignActiveNotification].map { nombre in
            // Sleep, a locked screen or another user: the take never outlives the person.
            ws.addObserver(forName: nombre, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cortar() }
            }
        }
        // At once: by default the system holds it back while another app is in front.
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(cortar), name: Notification.Name("com.apple.screenIsLocked"),
            object: nil, suspensionBehavior: .deliverImmediately
        )
    }

    /// The device went to sleep, was locked or changed user: the microphone closes, what was said
    /// goes only to the clipboard, and the shortcuts stay armed.
    @objc func cortar() {
        soltarSuelta()
        destino = nil
        switch fase {
        case .grabando: terminar()
        case .aviso: cerrar() // It may be showing what was said.
        default: break
        }
    }

    // MARK: The shortcuts' settings

    /// Reads the next keys as `m`'s shortcut (Esc keeps the one it had). The shortcuts rest
    /// meanwhile, so the current one can be pressed too.
    func leer(_ m: ModoDictado) {
        dejarDeLeer()
        apagar()
        leyendo = m
        grabador = GrabadorAtajo()
        anunciar("Pulsa el atajo nuevo para «\(m.titulo)». Esc para dejar el que había.")
        monitorLectura = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] e in
            MainActor.assumeIsolated { self?.leida(e) ?? false } ? nil : e
        }
    }

    func dejarDeLeer() {
        guard leyendo != nil else { return }
        leyendo = nil
        problema = nil
        olvidarToque()
        if let monitorLectura { NSEvent.removeMonitor(monitorLectura) }
        monitorLectura = nil
        arrancar()
    }

    func leida(_ e: NSEvent) -> Bool {
        guard let m = leyendo else { return false }
        // The Return or Space that pressed the button, still down.
        if e.type == .keyDown, e.isARepeat { return true }
        let r = e.type == .keyDown
            ? grabador.tecla(e.keyCode, e.modifierFlags)
            : grabador.modificadora(e.keyCode, e.modifierFlags)
        // Another press may be the second tap, however long it is held.
        unToque?.plazo.cancel()
        switch r {
        case .cancela:
            dejarDeLeer()
        case let .atajo(a) where a.esSuelta && m != .mantener:
            if unToque?.atajo == a { return leido(m, a.deDosToques) }
            esperarOtroToque(m, a)
        case let .atajo(a):
            leido(m, a)
        case nil:
            // It was not one, and everything is up again.
            if let a = unToque?.atajo, e.modifierFlags.isDisjoint(with: [.control, .option, .shift, .command, .function]) {
                esperarOtroToque(m, a)
            }
        }
        return true
    }

    private func esperarOtroToque(_ m: ModoDictado, _ a: AtajoDictado) {
        olvidarToque()
        unToque = (a, Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { self?.leido(m, a) }
        })
    }

    private func olvidarToque() {
        unToque?.plazo.cancel()
        unToque = nil
    }

    @discardableResult
    private func leido(_ m: ModoDictado, _ a: AtajoDictado) -> Bool {
        olvidarToque()
        problema = cambiar(m, a)
        if let problema { anunciar(problema) } else {
            dejarDeLeer()
            anunciar("\(m.titulo): \(a.nombre)")
        }
        return true
    }

    /// Sets (or, with `nil`, removes) a shortcut and remembers it. What it returns is why it cannot.
    @discardableResult
    func cambiar(_ m: ModoDictado, _ a: AtajoDictado?) -> String? {
        if let p = a?.problema(para: m, en: atajos) { return p }
        atajos[m] = a
        defaults.set(try? JSONEncoder().encode(atajos), forKey: Self.claveAtajos)
        apagar()
        arrancar()
        return nil
    }

    // MARK: The keys

    private static let idEscape: UInt32 = 100
    private static let idEscapeCombinada: UInt32 = 101

    private func global(_ id: UInt32, _ baja: Bool) {
        if id == Self.idEscape || id == Self.idEscapeCombinada {
            guard baja else { return }
            _ = suelta.otra() // Fn + Esc: releasing Fn afterwards is not a tap.
            escape()
        } else if ModoDictado.allCases.indices.contains(Int(id)) {
            let m = ModoDictado.allCases[Int(id)]
            aplicar(gesto.on(baja ? .pulsa(m) : .suelta(m)))
        }
    }

    /// The event's key code is the key that changed; the flags also ride on the others' changes.
    private func modificadoras(_ e: NSEvent) {
        let suyos = atajos.filter { $0.value.esSuelta && $0.value.tecla == e.keyCode }
        guard let a = suyos.first?.value else {
            // Another modifier while ours is held (right ⌘ + ⇧): the start of someone else's shortcut.
            suelta.otra().forEach { aplicar(gesto.on($0)) }
            return
        }
        let baja = a.pulsada(en: e.modifierFlags.rawValue)
        monitoresTeclas.forEach(NSEvent.removeMonitor)
        // The other keys and the clicks (right ⌘ + click) are watched only while ours is held.
        monitoresTeclas = baja ? Self.monitorear(
            [.keyDown, .systemDefined, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] e in
            self?.tecla(e) ?? false
        } : []
        // Nobody watches the other keys between the two taps: their count does.
        if baja, Pegado.pulsaciones != pulsacionesAlSoltar { _ = suelta.otra() }
        if !baja { pulsacionesAlSoltar = Pegado.pulsaciones }
        let k = TeclaSuelta.Tecla(codigo: a.tecla, simple: suyos.first { $0.value.doble != true }?.key,
                                  doble: suyos.first { $0.value.doble == true }?.key)
        suelta.cambia(k, baja: baja, en: e.timestamp, enCurso: gesto.enCurso).forEach { aplicar(gesto.on($0)) }
    }

    private func soltarSuelta() {
        monitoresTeclas.forEach(NSEvent.removeMonitor)
        monitoresTeclas = []
        suelta = TeclaSuelta()
    }

    /// `true`: the event was ours (Esc): this app's other handlers must not act on it too.
    private func tecla(_ e: NSEvent) -> Bool {
        if e.type == .systemDefined, e.subtype.rawValue != Self.subtipoTeclasMedios { return false }
        let esc = e.type == .keyDown && e.keyCode == Self.teclaEscape && toma != nil
        if esc { escape() }
        suelta.otra().forEach { aplicar(gesto.on($0)) }
        return esc
    }

    /// Also while the words are on their way: they are thrown away.
    private func escape() {
        guard toma != nil else { return }
        _ = gesto.on(.escape)
        cancelar()
    }

    /// The menu bar's button: like the hands-free shortcut, which also ends it.
    func dictarManosLibres() {
        dejarDeLeer()
        aplicar(gesto.on(.pulsa(.manosLibres)))
        aplicar(gesto.on(.suelta(.manosLibres)))
    }

    /// Another account on this Mac: the last one's words are not its business.
    func olvidarRecientes() {
        recientes = []
        secreto = true // Nor those still on their way; the next take says again.
        if hayAviso { cerrar() }
    }

    func aplicar(_ accion: GestoDictado.Accion?) {
        switch accion {
        case let .empieza(m): empezar(m)
        case .termina: terminar()
        case .cancela: cancelar()
        case nil: break
        }
    }

    // MARK: The take

    private func empezar(_ m: ModoDictado) {
        // The first of two taps, not opened yet.
        if enEspera, fase == .transcribiendo {
            toma?.cancelar()
            toma = nil
        }
        // The last one's words are still on their way: one at a time, like the agent.
        guard toma == nil else {
            _ = gesto.on(.tomaTerminada)
            return
        }
        guard pidiendoMicro == nil else {
            _ = gesto.on(.tomaTerminada)
            return avisar(Textos.dictadoPideMicro)
        }
        fin?.cancel()
        destino = NSWorkspace.shared.frontmostApplication?.processIdentifier
        propias = atajos[m]?.esSuelta == true ? 0 : m == .mantener ? 1 : 2
        secreto = enPantalla && IsSecureEventInputEnabled() // A test must not depend on the Mac it runs on.
        nivel = 0
        abierta = false
        visible = false
        fase = .grabando(m)
        // Esc as a hot key, only during the take: it cancels and the app in front never sees it.
        if enPantalla { _ = teclas.registrar(Self.idEscape, AtajoDictado(tecla: Self.teclaEscape)) }
        if enPantalla, let a = atajos[m], a.modificadoras != 0, a.flags != [.option, .command] {
            // The combination's own modifiers may still be down when Esc is pressed (⌥⌘Esc is
            // the system's «Forzar salida»).
            _ = teclas.registrar(Self.idEscapeCombinada, AtajoDictado(Self.teclaEscape, a.flags))
        }
        // No take outlives 5 minutes (Sito): a key left pressed, a hands-free take forgotten.
        despues(.seconds(300)) { $0.terminar() }
        let t = TomaSistema(m, silencio: silencio, reserva: reserva) { [weak self] in self?.pasa($0) }
        toma = t
        // A lone key is also the start of other shortcuts (Fn + arrow, right ⌘ + C): held a moment
        // it is a dictation; before that nothing opens and nothing shows.
        // With two taps on the same key, a tap must open nothing either.
        let a = atajos[m]
        enEspera = m == .mantener && a?.esSuelta == true
        let espera = atajos.values.contains { $0 == a?.deDosToques } ? TeclaSuelta.toque : 0.15
        t.empezar(espera: enEspera ? .seconds(espera) : .zero)
    }

    /// The person (or a limit) ended it: the text comes later, in `pasa`.
    private func terminar() {
        guard case .grabando = fase else { return }
        _ = gesto.on(.tomaTerminada)
        fin?.cancel()
        fase = .transcribiendo
        nivel = 0
        toma?.terminar()
    }

    private func cancelar() {
        let vista = visible
        cerrar()
        if vista { anunciar("Dictado cancelado") }
    }

    private func pasa(_ s: TomaSistema.Suceso) {
        switch s {
        case .abriendo:
            enEspera = false
            visible = true
            panel?.mostrar()
        case .abierta:
            abierta = true
            if case .grabando(let m) = fase { anunciar(m == .manosLibres ? "Dictando, manos libres" : "Dictando") }
        case .nivel(let n):
            nivel = n
        case .transcribiendo:
            _ = gesto.on(.tomaTerminada)
            fin?.cancel()
            fase = .transcribiendo
            nivel = 0
        case let .texto(dicho, parcial, incompleto):
            let texto = Pegado.limpio(dicho)
            let app = destino, vista = visible
            cerrar()
            if texto.isEmpty {
                if let incompleto {
                    avisar(Textos.incompleto(incompleto, hayTexto: false), fallo: true)
                } else if parcial { avisar(Textos.dictadoFallido) } else if vista { anunciar("No he oído nada") }
                return
            }
            let pulsaciones = Pegado.pulsaciones
            // Never pasted with words missing: it is copied, and shown with why.
            let r = entregar(texto, app, ultimo.map { $0.app == app && pulsaciones &- $0.pulsaciones <= propias } ?? false,
                             incompleto == nil)
            guard r != .nada else { return avisar(Textos.dictadoSinCopiar, fallo: true) }
            if !secreto, r != .oculto { recientes = Array(([Dicho(texto: texto)] + recientes).prefix(5)) }
            let enviado = r == .pegado || r == .quiza
            // The ⌘V just sent is counted too, a moment later.
            ultimo = enviado ? app.map { ($0, pulsaciones &+ 1) } : nil
            let avisos = [incompleto.map { Textos.incompleto($0, hayTexto: true) },
                          r == .pegado ? nil : enviado ? Textos.dictadoQuiza : Textos.dictadoCopiado,
                          parcial && incompleto == nil ? Textos.dictadoIncompleto : nil].compactMap(\.self)
            if avisos.isEmpty { anunciar("Dictado escrito") } else {
                avisar(avisos.joined(separator: " "), fallo: incompleto != nil,
                       dicho: !secreto && (r == .quiza || r == .copiado) ? texto : nil)
            }
        case .fallo(let motivo):
            pidiendoMicro = toma
            cerrar()
            avisar(motivo, fallo: motivo != Textos.dictadoPideMicro)
        }
    }

    var hayAviso: Bool { if case .aviso = fase { true } else { false } }

    /// The notice's ✕.
    func cerrarAviso() {
        guard hayAviso else { return }
        // That click was not in the text: the next dictation still follows the last one.
        ultimo?.pulsaciones &+= 1
        cerrar()
    }

    /// Back to rest, whatever there was: an open take is thrown away.
    private func cerrar() {
        _ = gesto.on(.tomaTerminada)
        fin?.cancel()
        fin = nil
        teclas.quitar(Self.idEscape)
        teclas.quitar(Self.idEscapeCombinada)
        toma?.cancelar()
        toma = nil
        enEspera = false
        destino = nil
        // Only a take built the (lazy) panel: until the first one it is never created.
        if visible { panel?.ocultar() }
        visible = false
        nivel = 0
        fase = .reposo
    }

    private func avisar(_ texto: String, fallo: Bool = false, dicho: String? = nil) {
        fase = .aviso(texto, fallo: fallo, dicho: dicho)
        visible = true
        panel?.mostrar()
        anunciar([texto, dicho].compactMap(\.self).joined(separator: " "))
        // Time to read it: some 18 characters a second.
        let lectura = min(12, Double(texto.count + (dicho?.count ?? 0)) / 18)
        despues(.seconds(max(fallo ? 6 : 4, lectura))) { $0.cerrar() }
    }

    private func despues(_ d: Duration, _ f: @escaping (DictadoSistema) -> Void) {
        fin?.cancel()
        fin = Task { [weak self] in
            try? await Task.sleep(for: d)
            guard !Task.isCancelled, let self else { return }
            f(self)
        }
    }

    /// The panel never takes the focus, so VoiceOver hears the take through announcements.
    private func anunciar(_ texto: String) {
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [.announcement: texto, .priority: NSAccessibilityPriorityLevel.high.rawValue]
        )
    }

    /// The same handler for other apps (global: it can only watch) and for this app's own
    /// windows (local; global monitors skip them). `f` returns `true` to swallow a local event.
    /// AppKit calls both on the main thread.
    private static func monitorear(_ tipo: NSEvent.EventTypeMask, _ f: @escaping (NSEvent) -> Bool) -> [Any] {
        let global = NSEvent.addGlobalMonitorForEvents(matching: tipo) { e in
            _ = MainActor.assumeIsolated { f(e) }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: tipo) { e in
            MainActor.assumeIsolated { f(e) } ? nil : e
        }
        return [global, local].compactMap(\.self)
    }
}
