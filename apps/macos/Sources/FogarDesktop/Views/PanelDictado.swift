import AppKit
import SwiftUI

/// The dictation panel (spec S10): small, floating over every app and Space (full screen too),
/// and it never takes the focus, so the text can be pasted where the person was typing. Clicks go
/// through it, but for a notice's ✕. Shown at the foot of the screen under the pointer.
final class PanelDictado {
    private let panel: NSPanel
    private weak var modelo: DictadoSistema?
    private var monitores: [Any] = []
    /// Where the ✕ is, from the top left of the panel; empty without one.
    private var cierre = CGRect.zero
    private var salida: Task<Void, Never>?
    /// Room for the longest notice; the capsule inside takes what it needs.
    private static let tamano = NSSize(width: 460, height: 210)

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
        self.modelo = modelo
        panel.contentView = Vista(rootView: ContenidoPanel(modelo: modelo) { [weak self] in self?.cambiarCierre($0) })
    }

    func mostrar() {
        salida?.cancel()
        if modelo?.hayAviso != true { cambiarCierre(.zero) }
        if let zona = NSScreen.delPuntero?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: zona.midX - Self.tamano.width / 2, y: zona.minY + 16))
        }
        panel.orderFrontRegardless()
    }

    /// The first click counts, though the app in front is another.
    private final class Vista: NSHostingView<ContenidoPanel> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    /// The window takes clicks only while the pointer is on the ✕: all the rest of it, also what
    /// is transparent, would take them from the app below.
    private func cambiarCierre(_ zona: CGRect) {
        // One that is fading out still says where it is.
        cierre = modelo?.hayAviso == true ? zona : .zero
        monitores.forEach(NSEvent.removeMonitor)
        monitores = []
        atender()
        guard !cierre.isEmpty else { return }
        let mira: (NSEvent) -> Void = { [weak self] _ in MainActor.assumeIsolated { self?.atender() } }
        monitores = [NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: mira),
                     NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { mira($0); return $0 }].compactMap(\.self)
    }

    private func atender() {
        panel.ignoresMouseEvents = !Self.toca(NSEvent.mouseLocation, cierre, en: panel.frame)
    }

    /// `punto` and `ventana` count from the bottom of the screen, `zona` from the top of the window.
    static func toca(_ punto: CGPoint, _ zona: CGRect, en ventana: CGRect) -> Bool {
        zona.contains(CGPoint(x: punto.x - ventana.minX, y: ventana.maxY - punto.y))
    }

    /// The content fades by itself when the take ends; the window goes after it.
    func ocultar() {
        salida?.cancel()
        cambiarCierre(.zero)
        salida = Task { [panel] in
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled { panel.orderOut(nil) }
        }
    }
}

extension NSScreen {
    /// The one with the pointer: where the person is.
    static var delPuntero: NSScreen? {
        let raton = NSEvent.mouseLocation
        return screens.first { NSMouseInRect(raton, $0.frame, false) } ?? main
    }
}

/// What the floating panels (dictation, alerts) are drawn on.
struct FondoFlotante: View {
    let radio: CGFloat
    @Environment(\.accessibilityReduceTransparency) private var opaco

    var body: some View {
        let _ = cuerpo("FondoFlotante")
        let forma = RoundedRectangle(cornerRadius: radio, style: .circular)
        ZStack {
            forma.fill(opaco ? AnyShapeStyle(Color.noche) : AnyShapeStyle(.regularMaterial))
            // The tint keeps the text's contrast over any app behind.
            forma.fill(Color.noche.opacity(opaco ? 1 : 0.82))
            forma.strokeBorder(Color.veta)
        }
    }
}

/// Fogar's own line (the brand's) says it all, without words (Sito, 2026-12-16): flat while the
/// microphone opens, alive with the voice, and with an ember running along it while the words
/// come. Hands-free also shows the key that ends it: nothing else on screen would.
struct ContenidoPanel: View {
    let modelo: DictadoSistema
    var alCambiarCierre: (CGRect) -> Void = { _ in }
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        let _ = cuerpo("ContenidoPanel")
        VStack {
            Spacer(minLength: 0)
            // Nothing is drawn at rest: the hidden panel must cost nothing.
            if modelo.visible {
                contenido
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .frame(minHeight: 44)
                    .background { FondoFlotante(radio: 22) }
                    .shadow(color: .black.opacity(0.28), radius: 12, y: 4)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(etiqueta)
                    .accessibilityActions {
                        if modelo.hayAviso { Button("Cerrar el aviso") { modelo.cerrarAviso() } }
                    }
                    .transition(reduce ? .opacity : .opacity.combined(with: .offset(y: 6)))
            }
        }
        .padding(.bottom, 20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Panels move with a spring without bounce; under reduce motion only the fade (DESIGN.md).
        .animation(reduce ? .easeOut(duration: Medida.rapido) : .spring(response: 0.35, dampingFraction: 1), value: modelo.fase)
        .animation(reduce ? .easeOut(duration: Medida.rapido) : .spring(response: 0.35, dampingFraction: 1), value: modelo.visible)
    }

    @ViewBuilder private var contenido: some View {
        switch modelo.fase {
        case .reposo: EmptyView()
        case .grabando, .transcribiendo:
            HStack(spacing: 14) {
                // The same view in both: the line changes, it is not replaced.
                LineaDeVoz(modelo: modelo).frame(width: 128, height: 24)
                if modelo.fase == .grabando(.manosLibres), let a = modelo.atajos[.manosLibres] {
                    HStack(spacing: 4) {
                        ForEach(a.deUnToque.nombre.split(separator: " "), id: \.self) { t in
                            Text(t).font(Tipo.texto(12, peso: 550)).foregroundStyle(Color.hueso)
                                .padding(.horizontal, 6)
                                .frame(minWidth: 20, minHeight: 20)
                                .background(RoundedRectangle(cornerRadius: 5).fill(Color.veloAlto))
                        }
                        Text("termina").font(Tipo.texto(12)).foregroundStyle(Color.huesoSuave).padding(.leading, 2)
                    }
                    .fixedSize()
                    .transition(.opacity)
                }
            }
        case let .aviso(texto, fallo, dicho):
            HStack(spacing: 10) {
                if fallo { EstadoIcono(tono: .bad) }
                VStack(alignment: .leading, spacing: 4) {
                    if let dicho {
                        Text(dicho).font(Tipo.texto(14)).foregroundStyle(Color.hueso).lineLimit(5)
                    }
                    Text(texto).font(Tipo.texto(dicho == nil ? 14 : 12))
                        .foregroundStyle(dicho == nil ? Color.hueso : .huesoSuave).lineLimit(3)
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                Button { modelo.cerrarAviso() } label: {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.huesoSuave)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Color.veloAlto))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Cerrar")
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { alCambiarCierre($0) }
            }
            .frame(maxWidth: 400)
            .fixedSize(horizontal: max(texto.count, dicho?.count ?? 0) < 50, vertical: true)
        }
    }

    private var etiqueta: String {
        switch modelo.fase {
        case .reposo: ""
        case .grabando where !modelo.abierta: "Abriendo el micrófono"
        case .grabando(.mantener): "Dictando mientras mantienes el atajo"
        case .grabando(.manosLibres): "Dictando, manos libres"
        case .grabando(.hastaCallar): "Dictando, termina al callarte"
        case .transcribiendo: "Escribiendo lo que has dicho"
        case let .aviso(texto, _, dicho): [texto, dicho].compactMap(\.self).joined(separator: " ")
        }
    }
}

/// The line, drawn 30 times a second only while there is a take.
struct LineaDeVoz: View {
    let modelo: DictadoSistema
    @State private var pulso = Pulso()
    @Environment(\.accessibilityReduceMotion) private var reduce

    /// The height follows the voice: up at once, down slowly, so syllables do not make it shiver.
    final class Pulso {
        private(set) var alto = 0.0
        private var antes: TimeInterval?

        func paso(_ t: TimeInterval, hacia meta: Double) -> Double {
            let dt = min(0.1, max(0, t - (antes ?? t)))
            antes = t
            alto += (meta - alto) * (1 - exp(-dt / (meta > alto ? 0.05 : 0.2)))
            return alto
        }
    }

    var body: some View {
        let _ = cuerpo("LineaDeVoz")
        let nivel = modelo.abierta ? Double(modelo.nivel) / 255 : 0
        let escribe = modelo.fase == .transcribiendo
        TimelineView(.animation(minimumInterval: 1 / 30)) { linea in
            Canvas { ctx, s in
                let t = linea.date.timeIntervalSinceReferenceDate
                // Open and quiet it still breathes a little: it is listening.
                let meta = escribe || !modelo.abierta ? 0 : 0.08 + 0.92 * nivel
                let alto = pulso.paso(t, hacia: meta)
                let fase = reduce ? 0 : t.truncatingRemainder(dividingBy: 600)
                let trazo = Self.trazo(en: s, alto: alto, fase: fase)
                let estilo = StrokeStyle(lineWidth: 2.25, lineCap: .round, lineJoin: .round)
                ctx.stroke(trazo, with: .color(.hueso.opacity(modelo.abierta ? 1 : 0.45)), style: estilo)
                // The flame is «happening now»: in the middle while there is a voice, travelling
                // while the words come (still, in the middle, under reduce motion).
                let x = escribe && !reduce ? 0.5 - 0.5 * cos(t * 2 * .pi / 1.8) : 0.5
                let luz = escribe ? 1 : min(1, alto * 1.4)
                guard luz > 0.05 else { return }
                let ancho = escribe ? 0.16 : 0.42
                ctx.stroke(trazo, with: .radialGradient(
                    Gradient(colors: [.llama.opacity(luz), .llama.opacity(0)]),
                    center: CGPoint(x: x * s.width, y: s.height / 2), startRadius: 0, endRadius: ancho * s.width), style: estilo)
            }
        }
    }

    /// Two waves of different pace under one bell, so the ends stay on the line.
    static func trazo(en s: CGSize, alto: Double, fase: Double) -> Path {
        Path { p in
            let n = 64
            for i in 0...n {
                let u = Double(i) / Double(n)
                let onda = 0.62 * sin(2 * .pi * 2.2 * u - fase * 6) + 0.38 * sin(2 * .pi * 3.7 * u - fase * 9.5)
                let y = s.height / 2 + (s.height / 2 - 1.5) * alto * pow(sin(.pi * u), 1.4) * onda
                let q = CGPoint(x: 1.5 + u * (s.width - 3), y: y)
                if i == 0 { p.move(to: q) } else { p.addLine(to: q) }
            }
        }
    }
}
