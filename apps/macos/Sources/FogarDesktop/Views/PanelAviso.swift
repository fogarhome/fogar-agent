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
    /// Where the alert opened: it stays on that screen while there is one.
    private var zona = CGRect.zero
    static let ancho: CGFloat = 400
    private static let margen: CGFloat = 16
    /// After an alert is in, before it takes clicks and keys.
    private static let respiro: TimeInterval = 0.5
    private var observando = false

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
        panel.alDeslizar = { [unowned self] in deslizar($0) }
        panel.alSoltar = { [unowned modelo] in modelo.teclado(false) }
        vista.rootView.alMedir = { [weak self] in self?.colocar($0) }
    }

    func mostrar() {
        paso?.cancel()
        panel.desde = nil
        observar()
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
            panel.desde = ProcessInfo.processInfo.systemUptime + Self.respiro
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
            dejarDeObservar()
            modelo.borrado()
        }
    }

    /// Two fingers to the right, as with a system notification: the card follows them and goes, or
    /// comes back if they fall short.
    private func deslizar(_ paso: Deslizamiento.Paso) {
        let casa = Self.marco(panel.frame.size, en: zona).origin
        switch paso {
        case .sigue(let x):
            panel.setFrameOrigin(CGPoint(x: casa.x + x, y: casa.y))
            panel.alphaValue = max(0, 1 - x / Self.ancho)
        case .fuera:
            panel.alphaValue = 0
            modelo.descartar()
        case .vuelve:
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = Medida.rapido
                panel.animator().setFrame(CGRect(origin: casa, size: panel.frame.size), display: true)
                panel.animator().alphaValue = 1
            }
            // Back under a still pointer there may be no «entered» either.
            modelo.puntero(encima: CGRect(origin: casa, size: panel.frame.size).contains(NSEvent.mouseLocation))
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

    /// Only while the panel is up: nothing of this wakes the app at rest.
    private func observar() {
        guard !observando else { return }
        observando = true
        NotificationCenter.default.addObserver(self, selector: #selector(recolocar),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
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

    private func dejarDeObservar() {
        observando = false
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    /// A display came, went or changed: a card left off screen would hold the ones waiting.
    @objc private func recolocar() {
        guard let z = (panel.screen ?? NSScreen.delPuntero)?.visibleFrame else { return }
        zona = z
        colocar(panel.frame.size)
        evaluar()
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

    /// A click or a key meant for something else (the alert before, the app below) must not answer
    /// this one: only what was pressed once it could be read counts, and never a held key.
    static func acepta(_ momento: TimeInterval, desde: TimeInterval?, repetida: Bool = false) -> Bool {
        desde.map { momento >= $0 } == true && !repetida
    }

    /// Takes the keyboard only for «Ir al aviso», never for a click.
    private final class Panel: NSPanel {
        var conTeclado = false
        /// From when the alert on show takes clicks and keys; `nil`: not yet.
        var desde: TimeInterval? { didSet { if desde == nil { gesto = false } } }
        /// The fingers came down on this alert, once it could be read.
        private var gesto = false
        var alEscape: () -> Void = {}
        var alDeslizar: (Deslizamiento.Paso) -> Void = { _ in }
        private var dedos = Deslizamiento()
        var alSoltar: () -> Void = {}
        override var canBecomeKey: Bool { conTeclado }

        override func resignKey() {
            super.resignKey()
            conTeclado = false
            alSoltar()
        }

        /// Return may come this way before `sendEvent`. The app's own ⌘ shortcuts go on, and so does
        /// a key for another window (AppKit offers it to all of them).
        override func performKeyEquivalent(with e: NSEvent) -> Bool {
            guard isKeyWindow else { return false }
            if !e.modifierFlags.contains(.command), e.type == .keyDown,
               !PanelAviso.acepta(e.timestamp, desde: desde, repetida: e.isARepeat) { return true }
            return super.performKeyEquivalent(with: e)
        }

        override func sendEvent(_ e: NSEvent) {
            if e.type == .leftMouseDown || e.type == .keyDown,
               !PanelAviso.acepta(e.timestamp, desde: desde, repetida: e.type == .keyDown && e.isARepeat) { return }
            // Before the text's own scroll, which would keep it. Fingers only: a wheel has no phase.
            if e.type == .scrollWheel, !e.phase.isEmpty || !e.momentumPhase.isEmpty {
                if e.phase == .began { dedos = Deslizamiento(); gesto = PanelAviso.acepta(e.timestamp, desde: desde) }
                guard gesto else { return super.sendEvent(e) }
                let s: CGFloat = e.isDirectionInvertedFromDevice ? 1 : -1
                if e.phase == .began || e.phase == .changed {
                    if let p = dedos.mover(x: e.scrollingDeltaX * s, y: e.scrollingDeltaY) { alDeslizar(p) }
                } else if e.phase == .ended || e.phase == .cancelled, let p = dedos.soltar() {
                    alDeslizar(e.phase == .ended ? p : .vuelve)
                }
                if dedos.lateral == true { return }
            }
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

/// A two-finger swipe over the alert: its first movement says whether it is sideways or the text's
/// own scroll, and it stays that way until the fingers leave.
struct Deslizamiento {
    enum Paso: Equatable { case sigue(CGFloat), fuera, vuelve }
    /// From here on, letting go puts the alert away.
    static let umbral: CGFloat = 80
    private(set) var lateral: Bool?
    private var x: CGFloat = 0

    mutating func mover(x dx: CGFloat, y dy: CGFloat) -> Paso? {
        if lateral == nil, dx != 0 || dy != 0 { lateral = abs(dx) > abs(dy) }
        guard lateral == true else { return nil }
        x += dx
        return .sigue(max(0, x))
    }

    func soltar() -> Paso? { lateral == true ? x >= Self.umbral ? .fuera : .vuelve : nil }
}
