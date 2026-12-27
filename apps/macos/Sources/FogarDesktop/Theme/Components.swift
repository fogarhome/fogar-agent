import AppKit
import SwiftUI

// The dashboard's components (FgBoton, FgEstado, FgCampo, the lienzo nodes) as native SwiftUI.

/// FgBoton: a pill. `principal` is the inverted ink (one per screen); `discreto`, a bone veil.
/// Presses to 97 % in 120 ms; disabled at 42 % opacity.
struct Pildora: ButtonStyle {
    enum Variante { case principal, discreto }
    var variante: Variante = .discreto
    var pequena = false
    var ocupado = false
    /// Fills the available width (the label and spinner stay centred together).
    var ancho = false

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var hover = false

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            if ocupado { Giro().frame(width: 14, height: 14) }
            configuration.label
        }
        .font(Tipo.texto(pequena ? 14 : 15, peso: 550))
        .lineLimit(1)
        .padding(.horizontal, pequena ? 14 : 20)
        .frame(maxWidth: ancho ? .infinity : nil, minHeight: pequena ? 32 : 40)
        .foregroundStyle(variante == .principal ? Color.sobreAccion : Color.hueso)
        .background(Capsule().fill(fondo(configuration)))
        .contentShape(Capsule())
        .scaleEffect(configuration.isPressed && isEnabled && !reduce ? 0.97 : 1)
        .opacity(isEnabled ? 1 : Medida.apagado)
        // Pressed at once, back in 120 ms; hover is not animated (DESIGN.md, Controls).
        .animation(configuration.isPressed ? nil : .easeOut(duration: Medida.pulsar), value: configuration.isPressed)
        .onHover { hover = $0 }
        .accessibilityAddTraits(ocupado ? .updatesFrequently : [])
    }

    private func fondo(_ c: Configuration) -> Color {
        switch variante {
        case .principal: hover && isEnabled ? .accionAlta : .accion
        case .discreto: hover && isEnabled ? .veloAlto : .velo
        }
    }
}

/// A word that does something (Quitar, Deshacer, Escuchar): a quiet pill that is there at rest,
/// stronger on hover, stronger still the moment it is pressed. Text actions keep the arrow cursor
/// (HIG Pointers); only links get the hand.
struct AccionTexto: ButtonStyle {
    /// Off where an icon already says «this is pressable» and a pill at rest would be noise.
    var fondoEnReposo = true
    @Environment(\.isEnabled) private var isEnabled
    @State private var hover = false

    func makeBody(configuration: Configuration) -> some View {
        Self.aspecto(configuration.label, hover: hover, pulsado: configuration.isPressed, activo: isEnabled,
                     fondoEnReposo: fondoEnReposo)
            .onHover { hover = $0 }
    }

    static func fondo(hover: Bool, pulsado: Bool, activo: Bool, fondoEnReposo: Bool) -> Color {
        guard activo else { return fondoEnReposo ? .velo : .clear }
        if pulsado { return .veloPulsado }
        if hover { return .veloAlto }
        return fondoEnReposo ? .velo : .clear
    }

    /// The look for given states, apart from the pointer.
    static func aspecto(_ label: some View, hover: Bool, pulsado: Bool, activo: Bool,
                        fondoEnReposo: Bool = true) -> some View {
        label
            .font(Tipo.texto(13, peso: 550))
            .foregroundStyle(activo && (hover || pulsado) ? Color.hueso : Color.huesoSuave)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 8)
            .frame(minHeight: 24)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(fondo(hover: hover, pulsado: pulsado, activo: activo, fondoEnReposo: fondoEnReposo)))
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .opacity(activo ? 1 : Medida.apagado)
    }
}

/// An icon alone (28 pt), quiet until the pointer is on it. Its label is the name VoiceOver reads.
struct BotonIcono: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @State private var hover = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(.iconOnly)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(isEnabled && (hover || configuration.isPressed) ? Color.hueso : Color.huesoSuave)
            .frame(width: 28, height: 28)
            .background(RoundedRectangle(cornerRadius: 8)
                .fill(AccionTexto.fondo(hover: hover, pulsado: configuration.isPressed, activo: isEnabled, fondoEnReposo: false)))
            .contentShape(RoundedRectangle(cornerRadius: 8))
            .opacity(isEnabled ? 1 : Medida.apagado)
            .onHover { hover = $0 }
    }
}

/// A button that goes somewhere (System Settings, another screen) inside a sentence: drawn as a
/// link, with the hand.
struct EnlaceBoton: ButtonStyle {
    @State private var dentro = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color.enlace)
            .underline()
            .opacity(configuration.isPressed ? 0.7 : 1)
            .onHover { dentro = $0; ($0 ? NSCursor.pointingHand : NSCursor.arrow).set() }
            // It often takes the pointer elsewhere: no exit comes then, so the hand would stay.
            .onDisappear { if dentro { NSCursor.arrow.set() } }
    }
}

/// The busy spinner of FgBoton (a ring with a gap). Still under reduce motion.
struct Giro: View {
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var vuelta = false
    var body: some View {
        Circle().trim(from: 0, to: 0.75)
            .stroke(style: StrokeStyle(lineWidth: 2, lineCap: .round))
            .rotationEffect(.degrees(vuelta ? 360 : 0))
            .onAppear {
                guard !reduce else { return }
                withAnimation(.linear(duration: 0.8).repeatForever(autoreverses: false)) { vuelta = true }
            }
            .accessibilityHidden(true)
    }
}

/// FgEstado, by the dashboard's status-marks (Sito, 2026-12-09): what is fine draws nothing, the
/// odd thing is said in words, and only a failure has a mark: the hearth's broken arch in `error`,
/// whose shape tells it apart without colour (WCAG 1.4.1). The slot stays, so a row never moves
/// when its state changes.
enum Tono: Equatable {
    case ok, warn, bad, off

    /// The colour of the phrase beside the mark.
    var colorTexto: Color {
        switch self {
        case .ok, .warn: .hueso
        case .bad: .error
        case .off: .huesoTenue
        }
    }
}

struct EstadoIcono: View {
    let tono: Tono
    var tam: CGFloat = 14

    var body: some View {
        Canvas { ctx, size in
            guard tono == .bad else { return }
            // status-marks §2, a 16-unit box: the arch stopping short, its right side fallen, the floor.
            // Half a unit of margin each side, so the round caps of the floor are not clipped.
            let s = size.width / 17
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: (x + 0.5) * s, y: (y + 0.5) * s) }
            var arco = Path()
            arco.move(to: p(2.6, 13.4)); arco.addLine(to: p(2.6, 8.6))
            arco.addArc(center: p(8, 8.6), radius: 5.4 * s, startAngle: .degrees(180), endAngle: .degrees(256.1), clockwise: false)
            arco.move(to: p(9.7, 5.2)); arco.addLine(to: p(13.4, 13.4))
            arco.move(to: p(1.1, 13.4)); arco.addLine(to: p(14.9, 13.4))
            ctx.stroke(arco, with: .color(.error),
                       style: StrokeStyle(lineWidth: tam <= 12 ? 1.75 : 1.6, lineCap: .round, lineJoin: .round))
        }
        .frame(width: tam, height: tam)
        .accessibilityHidden(true)
    }
}

/// FgEstado with its text.
struct Estado: View {
    let tono: Tono
    let texto: String
    var body: some View {
        HStack(spacing: 8) {
            EstadoIcono(tono: tono)
            // A failure's and an off phrase's colour win; otherwise the caller's style stays.
            if tono == .bad || tono == .off {
                Text(texto).foregroundStyle(tono.colorTexto).fontWeight(tono == .bad ? .semibold : nil)
            } else {
                Text(texto)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The lienzo node: thin glass over the living background, hairline inner border and top reflection.
struct Nodo: ViewModifier {
    var encendido = false
    var punteado = false
    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 56, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: Medida.radioNodo)
                    .fill(punteado ? Color.clear : Color.vidrioFino)
            }
            .overlay {
                RoundedRectangle(cornerRadius: Medida.radioNodo)
                    .strokeBorder(encendido ? Color.llama.opacity(0.42) : Color.vidrioBorde,
                                  style: StrokeStyle(lineWidth: 1, dash: punteado ? [5, 6] : []))
            }
            .overlay(alignment: .top) {
                if !punteado {
                    Rectangle().fill(Color.vidrioReflejo).frame(height: 1)
                        .padding(.horizontal, Medida.radioNodo / 2)
                }
            }
    }
}

extension View {
    func nodo(encendido: Bool = false, punteado: Bool = false) -> some View {
        modifier(Nodo(encendido: encendido, punteado: punteado))
    }

    /// `fg-meta`
    func meta() -> some View { font(Tipo.meta).foregroundStyle(Color.huesoTenue) }
    /// `fg-suave`
    func suave() -> some View { foregroundStyle(Color.huesoSuave) }
}

/// FgCampo: label, field, hint, and the error next to the field (with its triangle).
struct Campo<Field: View>: View {
    let etiqueta: String
    var pista: String?
    var error: String?
    @ViewBuilder let campo: Field
    @FocusState.Binding var enfocado: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(etiqueta).font(Tipo.etiqueta).foregroundStyle(Color.hueso)
            campo
                .textFieldStyle(.plain)
                .font(Tipo.texto(15))
                .foregroundStyle(Color.hueso)
                .padding(.horizontal, 14)
                .frame(height: 44)
                .background(RoundedRectangle(cornerRadius: Medida.radioNodo).fill(Color.noche))
                .overlay {
                    RoundedRectangle(cornerRadius: Medida.radioNodo)
                        .strokeBorder(error != nil ? Color.error : Color.veta, lineWidth: 1)
                }
                // FgCampo: the focus ring is a 2 pt bone outline outside the field, so an error
                // border stays visible while the field is focused.
                .overlay {
                    RoundedRectangle(cornerRadius: Medida.radioNodo + 3)
                        .strokeBorder(Color.hueso, lineWidth: 2)
                        .padding(-3)
                        .opacity(enfocado ? 1 : 0)
                }
                .focused($enfocado)
                // An error that appears while focus stays put (5 digits + Return) is still heard.
                .onChange(of: error) { _, e in if let e { AccessibilityNotification.Announcement(e).post() } }
                .accessibilityLabel(etiqueta)
                .accessibilityHint(error ?? pista ?? "")
            if let error {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    EstadoIcono(tono: .bad, tam: 12)
                    Text(error).foregroundStyle(Color.hueso)
                }
                .font(Tipo.meta)
                .accessibilityElement(children: .combine)
            } else if let pista {
                Text(pista).meta()
            }
        }
    }
}
