import AppKit
import SwiftUI

/// The dictation panel (spec S10): small, floating over every app and Space (full screen too),
/// and it never takes the focus, so the text can be pasted where the person was typing. Clicks go
/// through it. Shown at the foot of the screen under the pointer.
final class PanelDictado {
    private let panel: NSPanel
    /// Room for the longest notice; the capsule inside takes what it needs.
    private static let tamano = NSSize(width: 460, height: 84)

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
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.contentView = NSHostingView(rootView: ContenidoPanel(modelo: modelo))
    }

    func mostrar() {
        let raton = NSEvent.mouseLocation
        let pantalla = NSScreen.screens.first { NSMouseInRect(raton, $0.frame, false) } ?? NSScreen.main
        if let zona = pantalla?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: zona.midX - Self.tamano.width / 2, y: zona.minY + 16))
        }
        panel.orderFrontRegardless()
    }

    func ocultar() {
        panel.orderOut(nil)
    }
}

/// A wave that says «I am listening», a spinner while the words come, or a short notice. No live
/// text (Sito, 2026-12-16).
struct ContenidoPanel: View {
    let modelo: DictadoSistema

    var body: some View {
        VStack {
            Spacer(minLength: 0)
            // Nothing is drawn at rest: the hidden panel must cost nothing.
            if modelo.fase != .reposo {
                contenido
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(minWidth: 132, minHeight: 40)
                    .background(RoundedRectangle(cornerRadius: 20).fill(Color.piedraAlta))
                    .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(Color.hilo))
                    .shadow(color: .black.opacity(0.25), radius: 8, y: 2)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(etiqueta)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var contenido: some View {
        switch modelo.fase {
        case .reposo: EmptyView()
        case .grabando(let modo):
            HStack(spacing: 8) {
                Onda(niveles: modelo.niveles)
                if modo == .manosLibres {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.huesoSuave)
                }
            }
        case .transcribiendo:
            Giro().foregroundStyle(Color.hueso).frame(width: 16, height: 16)
        case .aviso(let texto):
            Text(texto).font(Tipo.texto(14)).foregroundStyle(Color.hueso)
                .multilineTextAlignment(.center).lineLimit(2)
        }
    }

    private var etiqueta: String {
        switch modelo.fase {
        case .reposo: ""
        case .grabando(.mantener): "Dictando mientras mantienes el atajo"
        case .grabando(.manosLibres): "Dictando, manos libres"
        case .grabando(.hastaCallar): "Dictando, termina al callarte"
        case .transcribiendo: "Escribiendo lo que has dicho"
        case .aviso(let texto): texto
        }
    }
}

/// The last levels the agent heard, newest on the right. It moves only when one arrives.
private struct Onda: View {
    let niveles: [UInt8]
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        HStack(spacing: 3) {
            ForEach(niveles.indices, id: \.self) { i in
                Capsule().fill(Color.hueso)
                    .frame(width: 3, height: 4 + 18 * CGFloat(niveles[i]) / 255)
            }
        }
        .frame(height: 24)
        .animation(reduce ? nil : .linear(duration: 0.07), value: niveles)
    }
}
