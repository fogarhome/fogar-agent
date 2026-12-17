import AppKit
import ApplicationServices

/// Dictation from any app (spec S10): the 🌐 Fn key's gestures (`GestoDictado`) and the floating
/// panel. In this step nothing is recorded or pasted yet (the agent's IPC v11 comes next): it is a
/// trial, off unless `defaults write <app> dictadoSistemaPrueba -bool true`.
///
/// Energy: at rest only a `flagsChanged` monitor is installed (it wakes on modifier keys only);
/// the `keyDown` monitor (Esc, another key while Fn is held) exists only during a take.
@Observable
final class DictadoSistema {
    static let clavePrueba = "dictadoSistemaPrueba"
    /// kVK_Function and kVK_Escape (Carbon's HIToolbox/Events.h).
    static let teclaFn: UInt16 = 63
    static let teclaEscape: UInt16 = 53

    /// The take's mode while one is open; `nil` = no take (the panel is hidden).
    private(set) var modo: GestoDictado.Modo?

    @ObservationIgnored private var gesto = GestoDictado()
    @ObservationIgnored private var fnPulsada = false
    @ObservationIgnored private var monitoresFn: [Any] = []
    @ObservationIgnored private var monitoresTeclas: [Any] = []
    @ObservationIgnored private var finAuto: Task<Void, Never>?
    @ObservationIgnored private lazy var panel = PanelDictado(modelo: self)

    func arrancar() {
        guard UserDefaults.standard.bool(forKey: Self.clavePrueba), monitoresFn.isEmpty else { return }
        // Without Accessibility the global monitor hears nothing (only this app's own windows).
        // The literal is kAXTrustedCheckOptionPrompt (a C global Swift 6 will not read here).
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        monitoresFn = Self.monitorear(.flagsChanged) { [weak self] e in self?.modificadoras(e) }
    }

    /// One edge of Fn per real change: the flag also rides on other modifier changes.
    private func modificadoras(_ e: NSEvent) {
        guard e.keyCode == Self.teclaFn else { return }
        let pulsada = e.modifierFlags.contains(.function)
        guard pulsada != fnPulsada else { return }
        fnPulsada = pulsada
        aplicar(gesto.on(pulsada ? .pulsa : .suelta, at: e.timestamp))
    }

    private func tecla(_ e: NSEvent) {
        aplicar(gesto.on(e.keyCode == Self.teclaEscape ? .escape : .otraTecla, at: e.timestamp))
    }

    private func aplicar(_ accion: GestoDictado.Accion?) {
        switch accion {
        case let .empieza(m):
            modo = m
            monitoresTeclas = Self.monitorear(.keyDown) { [weak self] e in self?.tecla(e) }
            panel.mostrar()
        case let .cambia(m):
            modo = m
            finAuto?.cancel()
            if m == .auto { simularFinAuto() }
        case .termina, .cancela:
            terminar()
        case nil:
            break
        }
    }

    // shortcut: the core will end `auto` on silence (IPC v11); until then it ends after 3 s.
    private func simularFinAuto() {
        finAuto = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self else { return }
            _ = self.gesto.on(.tomaTerminada, at: ProcessInfo.processInfo.systemUptime)
            self.terminar()
        }
    }

    private func terminar() {
        finAuto?.cancel()
        finAuto = nil
        modo = nil
        monitoresTeclas.forEach(NSEvent.removeMonitor)
        monitoresTeclas = []
        panel.ocultar()
    }

    /// The same handler for other apps (global; it cannot swallow the event) and for this app's
    /// own windows (local; global monitors skip them). AppKit calls both on the main thread.
    private static func monitorear(_ tipo: NSEvent.EventTypeMask, _ f: @escaping (NSEvent) -> Void) -> [Any] {
        let global = NSEvent.addGlobalMonitorForEvents(matching: tipo) { e in
            MainActor.assumeIsolated { f(e) }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: tipo) { e in
            MainActor.assumeIsolated { f(e) }
            return e
        }
        return [global, local].compactMap(\.self)
    }
}
