import AppKit
import ApplicationServices

/// Dictation from any app (spec S10): the person's shortcuts, one for each way to dictate
/// (`ModoDictado`), and the floating panel. In this step nothing is recorded or pasted yet: it is a
/// trial, off (its settings hidden too) unless `defaults write <app> dictadoSistemaPrueba -bool true`.
/// To take the Accessibility grant back after the trial: `tccutil reset Accessibility <bundle id>`.
///
/// Energy: at rest the combinations are system hot keys (nothing awake) and only a modifier key
/// alone (🌐 Fn) installs a `flagsChanged` monitor; the `keyDown` one exists only during its take.
/// Only key codes and modifier flags are read, never the characters typed.
@Observable
final class DictadoSistema {
    static let clavePrueba = "dictadoSistemaPrueba"
    static let claveAtajos = "atajosDictado"
    static let teclaEscape: UInt16 = 53
    /// NX_SUBTYPE_AUX_CONTROL_BUTTONS: brightness, volume… (Fn + F1 with standard F-keys).
    static let subtipoTeclasMedios: Int16 = 8

    /// The open take's mode; `nil` = no take (the panel is hidden).
    private(set) var modo: ModoDictado?
    /// A way without a shortcut is not in it.
    private(set) var atajos: [ModoDictado: AtajoDictado]
    /// Shortcuts the system did not take.
    private(set) var rechazados: Set<ModoDictado> = []
    /// Accessibility: a modifier key alone is heard in other apps only with it.
    private(set) var confiada = false
    /// The way whose new shortcut is being read, and why the last one tried was refused.
    private(set) var leyendo: ModoDictado?
    private(set) var problema: String?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var gesto = GestoDictado()
    @ObservationIgnored private var grabador = GrabadorAtajo()
    @ObservationIgnored private let teclas = TeclasGlobales()
    @ObservationIgnored private var activo = false
    @ObservationIgnored private var permisoPedido = false
    @ObservationIgnored private var suelta = TeclaSuelta()
    @ObservationIgnored private var monitoresSueltas: [Any] = []
    @ObservationIgnored private var monitoresTeclas: [Any] = []
    @ObservationIgnored private var monitorLectura: Any?
    @ObservationIgnored private var observadores: [NSObjectProtocol] = []
    @ObservationIgnored private var fin: Task<Void, Never>?
    @ObservationIgnored private lazy var panel = PanelDictado(modelo: self)

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        atajos = defaults.data(forKey: Self.claveAtajos)
            .flatMap { try? JSONDecoder().decode([ModoDictado: AtajoDictado].self, from: $0) }
            .map(AtajoDictado.validos) ?? AtajoDictado.porDefecto
        teclas.alPulsar = { [weak self] id, baja in self?.global(id, baja) }
    }

    var prueba: Bool { defaults.bool(forKey: Self.clavePrueba) }
    private var haySueltas: Bool { atajos.values.contains(where: \.esSuelta) }
    var faltaPermiso: Bool { haySueltas && !confiada }
    /// macOS does something of its own with 🌐 («Pulsar 🌐 para»; 0 = nothing). Read again
    /// whenever the app becomes active, back from System Settings.
    private(set) var fnOcupada = false

    /// At launch, and again whenever the app becomes active: the grant may have arrived (global
    /// monitors installed while untrusted may stay deaf, so they are installed again) or the
    /// trial may have been switched off.
    func arrancar() {
        if observadores.isEmpty { observar() }
        guard prueba else {
            apagar()
            return
        }
        guard leyendo == nil else { return }
        fnOcupada = atajos.values.contains(.fn)
            && UserDefaults(suiteName: "com.apple.HIToolbox")?.object(forKey: "AppleFnUsageType") as? Int != 0
        let ahora = AXIsProcessTrusted()
        guard !activo || ahora != confiada else { return }
        apagar()
        activo = true
        confiada = ahora
        rechazados = []
        for (i, m) in ModoDictado.allCases.enumerated() {
            guard let a = atajos[m], !a.esSuelta else { continue }
            if !teclas.registrar(UInt32(i), a) { rechazados.insert(m) }
        }
        guard haySueltas else { return }
        if !ahora && !permisoPedido {
            permisoPedido = true
            // The literal is kAXTrustedCheckOptionPrompt (a C global Swift 6 will not read here).
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
        monitoresSueltas = Self.monitorear(.flagsChanged) { [weak self] e in
            self?.modificadoras(e)
            return false
        }
    }

    private func apagar() {
        terminar()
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

    /// The device went to sleep, was locked or changed user: end the take, keep the shortcuts armed.
    @objc private func cortar() {
        soltarSuelta()
        guard modo != nil else { return }
        _ = gesto.on(.tomaTerminada)
        terminar()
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
        if let monitorLectura { NSEvent.removeMonitor(monitorLectura) }
        monitorLectura = nil
        arrancar()
    }

    private func leida(_ e: NSEvent) -> Bool {
        guard let m = leyendo else { return false }
        // The Return or Space that pressed the button, still down.
        if e.type == .keyDown, e.isARepeat { return true }
        let r = e.type == .keyDown
            ? grabador.tecla(e.keyCode, e.modifierFlags)
            : grabador.modificadora(e.keyCode, e.modifierFlags)
        switch r {
        case .cancela:
            dejarDeLeer()
        case let .atajo(a):
            problema = cambiar(m, a)
            if let problema { anunciar(problema) } else {
                dejarDeLeer()
                anunciar("\(m.titulo): \(a.nombre)")
            }
        case nil:
            break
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
            aplicar(gesto.on(.escape))
        } else if ModoDictado.allCases.indices.contains(Int(id)) {
            let m = ModoDictado.allCases[Int(id)]
            aplicar(gesto.on(baja ? .pulsa(m) : .suelta(m)))
        }
    }

    /// The event's key code is the key that changed; the flags also ride on the others' changes.
    private func modificadoras(_ e: NSEvent) {
        guard let (m, a) = atajos.first(where: { $0.value.esSuelta && $0.value.tecla == e.keyCode }) else {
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
        suelta.cambia(m, baja: baja).forEach { aplicar(gesto.on($0)) }
    }

    private func soltarSuelta() {
        monitoresTeclas.forEach(NSEvent.removeMonitor)
        monitoresTeclas = []
        suelta = TeclaSuelta()
    }

    /// `true`: the event was ours (Esc): this app's other handlers must not act on it too.
    private func tecla(_ e: NSEvent) -> Bool {
        if e.type == .systemDefined, e.subtype.rawValue != Self.subtipoTeclasMedios { return false }
        let esc = e.type == .keyDown && e.keyCode == Self.teclaEscape && modo != nil
        if esc { aplicar(gesto.on(.escape)) }
        suelta.otra().forEach { aplicar(gesto.on($0)) }
        return esc
    }

    private func aplicar(_ accion: GestoDictado.Accion?) {
        switch accion {
        case let .empieza(m):
            modo = m
            // Esc as a hot key, only during the take: it cancels and the app in front never sees it.
            _ = teclas.registrar(Self.idEscape, AtajoDictado(tecla: Self.teclaEscape))
            if let a = atajos[m], a.modificadoras != 0, a.flags != [.option, .command] {
                // The combination's own modifiers may still be down when Esc is pressed (⌥⌘Esc is
                // the system's «Forzar salida»).
                _ = teclas.registrar(Self.idEscapeCombinada, AtajoDictado(Self.teclaEscape, a.flags))
            }
            panel.mostrar()
            // shortcut: the core ends it on silence (IPC v14); until the take is real, after 3 s.
            acabar(en: m == .hastaCallar ? .seconds(3) : .seconds(300))
            anunciar(m == .manosLibres ? "Dictando, manos libres" : "Dictando")
        case .termina:
            terminar()
            anunciar("Dictado terminado")
        case .cancela:
            terminar()
            anunciar("Dictado cancelado")
        case nil:
            break
        }
    }

    /// No take outlives 5 minutes (Sito): a key left pressed, a hands-free take forgotten.
    private func acabar(en limite: Duration) {
        fin = Task { [weak self] in
            try? await Task.sleep(for: limite)
            guard !Task.isCancelled, let self else { return }
            _ = self.gesto.on(.tomaTerminada)
            self.terminar()
            self.anunciar("Dictado terminado")
        }
    }

    private func terminar() {
        fin?.cancel()
        fin = nil
        teclas.quitar(Self.idEscape)
        teclas.quitar(Self.idEscapeCombinada)
        // Only a take built the (lazy) panel: with the trial off it is never created.
        if modo != nil { panel.ocultar() }
        modo = nil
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
