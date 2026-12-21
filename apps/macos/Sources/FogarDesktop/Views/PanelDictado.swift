import AppKit
import SwiftUI

/// The dictation panel (spec S10): small, floating over every app and Space (full screen too),
/// and it never takes the focus, so the text can be pasted where the person was typing. Clicks go
/// through it. Shown at the foot of the screen under the pointer.
final class PanelDictado {
    private let panel: NSPanel
    private static let tamano = NSSize(width: 132, height: 40)

    init(modelo: DictadoSistema) {
        panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.tamano),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.contentView = NSHostingView(rootView: OndaDictado(modelo: modelo))
    }

    func mostrar() {
        let raton = NSEvent.mouseLocation
        let pantalla = NSScreen.screens.first { NSMouseInRect(raton, $0.frame, false) } ?? NSScreen.main
        if let zona = pantalla?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: zona.midX - Self.tamano.width / 2, y: zona.minY + 28))
        }
        panel.orderFrontRegardless()
    }

    func ocultar() {
        panel.orderOut(nil)
    }
}

/// A wave that says «I am listening». No live text (Sito, 2026-12-16).
private struct OndaDictado: View {
    let modelo: DictadoSistema
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        // Nothing animates while no take is open: the hidden panel must cost nothing.
        if let modo = modelo.modo {
            HStack(spacing: 8) {
                Barras(animadas: !reduce)
                if modo == .manosLibres {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.huesoSuave)
                }
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Capsule().fill(Color.piedraAlta))
            .overlay(Capsule().strokeBorder(Color.hilo))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.etiqueta(modo))
        }
    }

    private static func etiqueta(_ modo: ModoDictado) -> String {
        switch modo {
        case .mantener: "Dictando mientras mantienes el atajo"
        case .hastaCallar: "Dictando, termina al callarte"
        case .manosLibres: "Dictando, manos libres"
        }
    }
}

// shortcut: a stand-in wave; the agent's voice level replaces it with IPC v11.
private struct Barras: View {
    let animadas: Bool
    private let n = 9

    var body: some View {
        // 30 fps is plenty for a wave; a hands-free take can last minutes on a 120 Hz screen.
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animadas)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(spacing: 3) {
                ForEach(0..<n, id: \.self) { i in
                    let fase = t * 5 + Double(i) * 0.7
                    let alto = animadas ? 6 + 12 * abs(sin(fase) * cos(fase * 0.37)) : 8
                    Capsule().fill(Color.hueso).frame(width: 3, height: alto)
                }
            }
            .frame(height: 20)
        }
    }
}
