import AppKit
import Observation
import SwiftUI

/// How the app starts and is asked to come forward. With the app closed, the agent opens it in the
/// background for an alert that rings (`open -g … --args --solo-aviso`): then only the floating
/// alert shows, without the window, the Dock icon or the focus.
@Observable
final class DelegadoApp: NSObject, NSApplicationDelegate {
    /// Opened for an alert, and the window that comes with a launch has not been dealt with.
    private(set) var sinVentana = DelegadoApp.soloAviso(CommandLine.arguments)
    /// The person asked for the app: the view that can open the window takes it.
    var porAbrir = false

    static func soloAviso(_ argumentos: [String]) -> Bool { argumentos.dropFirst().contains("--solo-aviso") }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // In the Dock only while there is a window (`RootView`).
        if sinVentana { NSApp.setActivationPolicy(.accessory) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard sinVentana else { return }
        // macOS 14 opens it, and any version may restore it from the last time: `CierraVentana`.
        let suyas = NSApp.windows.filter { $0.isVisible && $0.canBecomeMain }
        for w in suyas { w.alphaValue = 0 }
        if suyas.isEmpty { sinVentana = false }
    }

    func ventanaCerrada() { sinVentana = false }

    /// The Dock, Finder or Spotlight activate the app and its window opens. The agent's `open -g` on
    /// an app already running does not: that one is not the person, and nothing comes forward.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if sender.isActive {
            porAbrir = true // SwiftUI does not open a window that was suppressed at launch.
            return true
        }
        Task {
            // The activation may come just after the event.
            try? await Task.sleep(for: .milliseconds(500))
            if sender.isActive {
                porAbrir = true
            } else if !sender.windows.contains(where: { $0.canBecomeMain && ($0.isVisible || $0.isMiniaturized) }) {
                sender.setActivationPolicy(.accessory) // `open` had put it back in the Dock.
            }
        }
        return false
    }
}

extension Scene {
    /// The window does not open at launch (macOS 15; before, `CierraVentana` closes it).
    func sinAbrirAlLanzar(_ v: Bool) -> some Scene {
        if #available(macOS 15, *) { return defaultLaunchBehavior(v ? .suppressed : .automatic) } else { return self }
    }
}

/// In the window's place when it came with a launch that only wanted the alert: closes it, unseen.
struct CierraVentana: NSViewRepresentable {
    let alCerrar: () -> Void

    func makeNSView(context: Context) -> Vista {
        let v = Vista()
        v.alCerrar = alCerrar
        return v
    }

    func updateNSView(_ v: Vista, context: Context) {}

    final class Vista: NSView {
        var alCerrar: () -> Void = {}

        override func viewWillMove(toWindow w: NSWindow?) {
            super.viewWillMove(toWindow: w)
            guard let w else { return }
            w.alphaValue = 0
            // Not while SwiftUI is still putting it up.
            DispatchQueue.main.async {
                w.close()
                w.alphaValue = 1
                self.alCerrar()
            }
        }
    }
}
