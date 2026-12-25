import AppKit
import SwiftUI

/// The alert's panel: floats top right, where macOS shows its notifications, over every app and
/// Space (full screen too), and never takes the focus by itself. The window is exactly the card,
/// so every click outside it reaches the app below.
final class PanelAviso {
    private let panel: Panel
    private let vista: Vista
    private unowned let modelo: Avisos
    /// The fade under way.
    private var paso: Task<Void, Never>?
    private var entrando = false
    /// Where the alert opened: it stays on that screen.
    private var zona = CGRect.zero
    static let ancho: CGFloat = 400
    private static let margen: CGFloat = 16

    init(modelo: Avisos) {
        self.modelo = modelo
        panel = Panel(contentRect: NSRect(x: 0, y: 0, width: Self.ancho, height: 100),
                      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.title = "Aviso de Fogar"
        vista = Vista(rootView: ContenidoAviso(modelo: modelo))
        // The window follows the card (`colocar`), never the other way round.
        vista.sizingOptions = [.intrinsicContentSize]
        panel.contentView = vista
        vista.alPuntero = { [unowned modelo] in modelo.puntero(encima: $0) }
        panel.alEscape = { [unowned modelo] in modelo.descartar() }
        panel.alSoltar = { [unowned modelo] in modelo.teclado(false) }
        vista.rootView.alMedir = { [weak self] in self?.colocar($0) }
        observar()
    }

    func mostrar() {
        paso?.cancel()
        if !panel.isVisible { panel.alphaValue = 0 }
        zona = NSScreen.delPuntero?.visibleFrame ?? .zero
        colocar(vista.fittingSize)
        panel.orderFrontRegardless()
        mirarPuntero()
        // The one before it may have had the keyboard.
        modelo.teclado(panel.isKeyWindow)
        entrando = true
        paso = Task {
            await fundir(a: 1, en: Medida.base)
            guard !Task.isCancelled else { return }
            entrando = false
            evaluar()
        }
    }

    func ocultar() {
        paso?.cancel()
        entrando = false
        paso = Task {
            await fundir(a: 0, en: Medida.rapido)
            guard !Task.isCancelled else { return }
            panel.orderOut(nil)
            modelo.borrado()
        }
    }

    func enfocar() {
        panel.conTeclado = true
        panel.makeKey()
    }

    /// Only a fade, so there is nothing to take away under Reduce Motion.
    private func fundir(a alfa: CGFloat, en s: TimeInterval) async {
        await NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = s
            panel.animator().alphaValue = alfa
        }
    }

    /// The card's top right corner stays put when it grows or shrinks.
    private func colocar(_ t: CGSize) {
        guard t.width > 0, t.height > 0 else { return }
        panel.setFrame(Self.marco(t, en: zona), display: true)
        panel.invalidateShadow()
        mirarPuntero()
    }

    /// A pointer that was already there sends no «entered».
    private func mirarPuntero() {
        modelo.puntero(encima: panel.isVisible && panel.frame.contains(NSEvent.mouseLocation))
    }

    static func marco(_ t: CGSize, en zona: CGRect) -> CGRect {
        CGRect(x: zona.maxX - margen - t.width, y: zona.maxY - margen - t.height, width: t.width, height: t.height)
    }

    // MARK: Can it be seen

    private func observar() {
        NotificationCenter.default.addObserver(self, selector: #selector(evaluar),
                                               name: NSWindow.didChangeOcclusionStateNotification, object: panel)
        let ws = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            ws.addObserver(self, selector: #selector(apagar), name: n, object: nil)
        }
        for n in [NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            ws.addObserver(self, selector: #selector(encender), name: n, object: nil)
        }
        let sistema = DistributedNotificationCenter.default()
        sistema.addObserver(self, selector: #selector(apagar), name: Notification.Name("com.apple.screenIsLocked"),
                            object: nil, suspensionBehavior: .deliverImmediately)
        sistema.addObserver(self, selector: #selector(encender), name: Notification.Name("com.apple.screenIsUnlocked"),
                            object: nil, suspensionBehavior: .deliverImmediately)
    }

    @objc private func evaluar() {
        guard !entrando else { return }
        modelo.enVista(panel.isVisible && panel.occlusionState.contains(.visible) && Self.alguienDelante)
    }

    @objc private func apagar() { modelo.pantallaApagada() }

    /// The session may still read as locked at the very moment of the notification: once more after.
    @objc private func encender() {
        evaluar()
        Task {
            try? await Task.sleep(for: .seconds(1))
            evaluar()
        }
    }

    /// The session is on this screen, unlocked, and the screen is on.
    private static var alguienDelante: Bool {
        guard CGDisplayIsAsleep(CGMainDisplayID()) == 0, let s = CGSessionCopyCurrentDictionary() as? [String: Any]
        else { return false }
        return s["CGSSessionScreenIsLocked"] as? Bool != true && s[kCGSessionOnConsoleKey as String] as? Bool != false
    }

    // MARK: Its window

    /// Takes the keyboard only for «Ir al aviso», never for a click.
    private final class Panel: NSPanel {
        var conTeclado = false
        var alEscape: () -> Void = {}
        var alSoltar: () -> Void = {}
        override var canBecomeKey: Bool { conTeclado }

        override func resignKey() {
            super.resignKey()
            conTeclado = false
            alSoltar()
        }

        override func sendEvent(_ e: NSEvent) {
            if e.type == .keyDown, e.keyCode == DictadoSistema.teclaEscape { alEscape() } else { super.sendEvent(e) }
        }
    }

    private final class Vista: NSHostingView<ContenidoAviso> {
        var alPuntero: (Bool) -> Void = { _ in }
        private var zona: NSTrackingArea?

        /// The first click counts, though the app in front is another.
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        /// Ours, because it has to work while another app is active.
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            guard zona == nil else { return }
            let z = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
            addTrackingArea(z)
            zona = z
        }

        override func mouseEntered(with event: NSEvent) {
            if event.trackingArea === zona { alPuntero(true) } else { super.mouseEntered(with: event) }
        }

        override func mouseExited(with event: NSEvent) {
            if event.trackingArea === zona { alPuntero(false) } else { super.mouseExited(with: event) }
        }
    }
}
