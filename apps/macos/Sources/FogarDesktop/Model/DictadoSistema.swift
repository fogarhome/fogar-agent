import AppKit
import ApplicationServices

/// Dictation from any app (spec S10): the 🌐 Fn key's gestures (`GestoDictado`) and the floating
/// panel. In this step nothing is recorded or pasted yet (the agent's IPC v11 comes next): it is a
/// trial, off unless `defaults write <app> dictadoSistemaPrueba -bool true`. To take the
/// Accessibility grant back after the trial: `tccutil reset Accessibility <bundle id>`.
///
/// Energy: at rest only a `flagsChanged` monitor is installed (it wakes on modifier keys only);
/// the `keyDown` monitor (Esc, another key while Fn is held) exists only during a take.
/// Only key codes and modifier flags are read, never the characters typed.
@Observable
final class DictadoSistema {
    static let clavePrueba = "dictadoSistemaPrueba"
    /// kVK_Function and kVK_Escape (Carbon's HIToolbox/Events.h).
    static let teclaFn: UInt16 = 63
    static let teclaEscape: UInt16 = 53
    /// NX_SUBTYPE_AUX_CONTROL_BUTTONS: brightness, volume… (Fn + F1 with standard F-keys).
    static let subtipoTeclasMedios: Int16 = 8

    /// The take's mode while one is open; `nil` = no take (the panel is hidden).
    private(set) var modo: GestoDictado.Modo?

    @ObservationIgnored private var gesto = GestoDictado()
    @ObservationIgnored private var fnPulsada = false
    @ObservationIgnored private var confiada = false
    @ObservationIgnored private var monitoresFn: [Any] = []
    @ObservationIgnored private var monitoresTeclas: [Any] = []
    @ObservationIgnored private var observadores: [NSObjectProtocol] = []
    @ObservationIgnored private var finAuto: Task<Void, Never>?
    @ObservationIgnored private lazy var panel = PanelDictado(modelo: self)

    /// At launch, and again whenever the app becomes active: the grant may have arrived (global
    /// monitors installed while untrusted may stay deaf, so they are installed again) or the
    /// trial may have been switched off.
    func arrancar() {
        if observadores.isEmpty { observar() }
        guard UserDefaults.standard.bool(forKey: Self.clavePrueba) else {
            apagar()
            return
        }
        let ahora = AXIsProcessTrusted()
        guard monitoresFn.isEmpty || (ahora && !confiada) else { return }
        if monitoresFn.isEmpty && !ahora {
            // The literal is kAXTrustedCheckOptionPrompt (a C global Swift 6 will not read here).
            // It prompts only while untrusted; without the grant only this app's windows are heard.
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
        apagar()
        confiada = ahora
        monitoresFn = Self.monitorear(.flagsChanged) { [weak self] e in
            self?.modificadoras(e)
            return false
        }
    }

    private func apagar() {
        terminar()
        monitoresFn.forEach(NSEvent.removeMonitor)
        monitoresFn = []
        fnPulsada = false
        gesto = GestoDictado()
    }

    private func observar() {
        let app = NotificationCenter.default
        let ws = NSWorkspace.shared.notificationCenter
        observadores = [
            app.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.arrancar() }
            },
        ] + [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
             NSWorkspace.sessionDidResignActiveNotification].map { nombre in
            // Sleep, a locked screen or another user: the take never outlives the person.
            ws.addObserver(forName: nombre, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cortar() }
            }
        }
    }

    /// One edge of Fn per real change: the flag also rides on other modifier changes.
    private func modificadoras(_ e: NSEvent) {
        guard e.keyCode == Self.teclaFn else { return }
        let pulsada = e.modifierFlags.contains(.function)
        guard pulsada != fnPulsada else { return }
        fnPulsada = pulsada
        aplicar(gesto.on(pulsada ? .pulsa : .suelta, at: e.timestamp))
    }

    /// `true`: the event was ours (Esc): this app's other handlers must not act on it too.
    private func tecla(_ e: NSEvent) -> Bool {
        if e.type == .systemDefined, e.subtype.rawValue != Self.subtipoTeclasMedios { return false }
        let esc = e.type == .keyDown && e.keyCode == Self.teclaEscape
        aplicar(gesto.on(esc ? .escape : .otraTecla, at: e.timestamp))
        return esc
    }

    private func aplicar(_ accion: GestoDictado.Accion?) {
        switch accion {
        case let .empieza(m):
            modo = m
            monitoresTeclas = Self.monitorear([.keyDown, .systemDefined]) { [weak self] e in
                self?.tecla(e) ?? false
            }
            panel.mostrar()
            anunciar("Dictando")
        case let .cambia(m):
            modo = m
            finAuto?.cancel()
            if m == .auto { simularFinAuto() }
            if m == .manosLibres { anunciar("Manos libres") }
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

    /// The device went to sleep or the session changed: end the take, keep the key armed.
    private func cortar() {
        guard modo != nil else { return }
        _ = gesto.on(.tomaTerminada, at: ProcessInfo.processInfo.systemUptime)
        terminar()
    }

    // shortcut: the core will end `auto` on silence (IPC v11); until then it ends after 3 s.
    private func simularFinAuto() {
        finAuto = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self else { return }
            _ = self.gesto.on(.tomaTerminada, at: ProcessInfo.processInfo.systemUptime)
            self.terminar()
            self.anunciar("Dictado terminado")
        }
    }

    private func terminar() {
        finAuto?.cancel()
        finAuto = nil
        monitoresTeclas.forEach(NSEvent.removeMonitor)
        monitoresTeclas = []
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
