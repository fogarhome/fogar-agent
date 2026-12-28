import AppKit
import Observation
import SwiftUI

/// How the app starts and is asked to come forward. With the app closed, the agent opens it in the
/// background for an alert that rings (`open -g … --args --solo-aviso`): then only the floating
/// alert shows, without the window, the Dock icon or the focus.
@Observable
final class DelegadoApp: NSObject, NSApplicationDelegate {
    /// Opened for an alert, and the window that may come with a launch has not been dealt with.
    private(set) var sinVentana = DelegadoApp.soloAviso(CommandLine.arguments)
    /// SwiftUI's own way to open the window. From the app itself, not from a view: with the window
    /// closed and the menu bar item hidden there is none, and a click must never be lost.
    @ObservationIgnored var abridor: (() -> Void)? {
        didSet { if porAbrir { DispatchQueue.main.async { self.abrirVentana() } } }
    }
    @ObservationIgnored private var porAbrir = false
    /// Whether it may quit now; if not, it has asked what to do with what is unsaved.
    @ObservationIgnored var alSalir: (() -> Bool)?
    /// When the last reopen came without the app being active.
    @ObservationIgnored var pedida: Date?

    static func soloAviso(_ argumentos: [String]) -> Bool { argumentos.dropFirst().contains("--solo-aviso") }

    /// The main window, for whoever asks for it; remembered if it is too early.
    func abrirVentana() {
        porAbrir = abridor == nil
        sinVentana = false
        pedida = nil
        for w in Self.principales where w.isMiniaturized { w.deminiaturize(nil) }
        abridor?()
    }

    private static var principales: [NSWindow] {
        NSApplication.shared.windows.filter { $0.canBecomeMain && ($0.isVisible || $0.isMiniaturized) }
    }

    // MARK: Launch

    func applicationWillFinishLaunching(_ notification: Notification) {
        // In the Dock only while there is a window (`RootView`).
        if sinVentana { NSApp.setActivationPolicy(.accessory) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard sinVentana else {
            // With «close windows when quitting» off, macOS also restores having had none.
            DispatchQueue.main.async { if Self.principales.isEmpty { self.abrirVentana() } }
            return
        }
        // macOS 14 opens it, and any version may restore it from the last time.
        let suyas = Self.principales
        for w in suyas { w.alphaValue = 0 }
        // Not while SwiftUI is still putting it up.
        DispatchQueue.main.async {
            // Not if the person asked for it meanwhile.
            if self.sinVentana { suyas.forEach { $0.close() } }
            for w in suyas { w.alphaValue = 1 }
            self.sinVentana = false
        }
    }

    /// The app goes on in the menu bar, also with its item hidden.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        alSalir?() == false ? .terminateCancel : .terminateNow
    }

    // MARK: Reopen

    enum Reapertura { case abrir, alMenu, nada }

    /// The Dock, Finder or Spotlight activate the app: its window opens. The agent's `open -g` on an
    /// app already running does not: nothing comes forward, but it had put the app back in the Dock.
    static func reapertura(activa: Bool, conVentana: Bool, oculta: Bool) -> Reapertura {
        if activa { return .abrir }
        return conVentana || oculta ? .nada : .alMenu
    }

    private var reapertura: Reapertura {
        Self.reapertura(activa: NSApp.isActive, conVentana: !Self.principales.isEmpty, oculta: NSApp.isHidden)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if reapertura == .abrir {
            // Also ours: SwiftUI opens none if it was suppressed at launch, or if the floating alert
            // counts as a visible window. There is only one, so twice is the same.
            abrirVentana()
            return true
        }
        pedida = Date()
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            if pedida != nil, reapertura == .alMenu { NSApp.setActivationPolicy(.accessory) }
        }
        return false
    }

    /// The activation may come after the event, and late on a busy Mac.
    func applicationDidBecomeActive(_ notification: Notification) {
        if let pedida, Date().timeIntervalSince(pedida) < 5 { abrirVentana() }
        pedida = nil
    }
}

extension Scene {
    /// The window does not open at launch, nor comes back from the last time (macOS 15; what still
    /// comes, the delegate closes).
    func sinAbrirAlLanzar(_ v: Bool) -> some Scene {
        if #available(macOS 15, *) {
            return defaultLaunchBehavior(v ? .suppressed : .automatic).restorationBehavior(v ? .disabled : .automatic)
        } else {
            return self
        }
    }
}
