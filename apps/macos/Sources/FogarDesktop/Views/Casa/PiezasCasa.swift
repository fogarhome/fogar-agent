import SwiftUI

/// A round button of a card (30 pt). `activo`: the state it stands for is the one now.
struct BotonCasa: View {
    let titulo: String
    let icono: String
    var activo: Bool?
    var lado: CGFloat = 30
    let accion: () -> Void

    var body: some View {
        let _ = cuerpo("BotonCasa")
        Button(titulo, systemImage: icono, action: accion)
            .buttonStyle(Estilo(activo: activo == true, lado: lado))
            .help(titulo)
            .accessibilityAddTraits(activo == true ? .isSelected : [])
    }

    private struct Estilo: ButtonStyle {
        let activo: Bool
        let lado: CGFloat
        @State private var hover = false
        @Environment(\.accessibilityReduceMotion) private var reduce

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .labelStyle(.iconOnly)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(activo ? Color.sobreAccion : .hueso)
                .frame(width: lado, height: lado)
                .background(Circle().fill(activo ? Color.accion : hover ? .veloPulsado : .veloAlto))
                .contentShape(Circle())
                .scaleEffect(configuration.isPressed && !reduce ? 0.96 : 1)
                .animation(configuration.isPressed ? nil : .easeOut(duration: Medida.pulsar), value: configuration.isPressed)
                .onHover { hover = $0 }
        }
    }
}

/// A small pill of a card or of the detail; `activo` as in `BotonCasa`.
struct PildoraCasa: ButtonStyle {
    var activo = false
    @State private var hover = false
    @Environment(\.accessibilityReduceMotion) private var reduce

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Tipo.texto(14, peso: 600)).lineLimit(1).fixedSize()
            .foregroundStyle(activo ? Color.sobreAccion : .hueso)
            .padding(.horizontal, 11).frame(height: 28)
            .background(Capsule().fill(activo ? Color.accion : hover ? .veloPulsado : .veloAlto))
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed && !reduce ? 0.97 : 1)
            .animation(configuration.isPressed ? nil : .easeOut(duration: Medida.pulsar), value: configuration.isPressed)
            .onHover { hover = $0 }
    }
}

/// The invisible slider over a drawing: seen at once, sent when the hand lets go. With the keyboard,
/// the arrows move it and it is sent when they stop.
struct Mando: View {
    let a: Aparato
    let nombre: String
    let texto: String
    let valor: Double
    let rango: ClosedRange<Double>
    let paso: Double
    /// The value under the pointer; `nil`, that place is not part of the control.
    let de: (CGPoint, CGSize) -> Double?
    let orden: (Double) -> Orden

    @Environment(Casa.self) private var casa
    @State private var tanteo = Tanteo()
    @State private var fuera = false
    @FocusState private var foco: Bool

    var body: some View {
        let _ = cuerpo("Mando")
        GeometryReader { g in
            Color.clear.contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { d in
                        if tanteo.valor == nil, !fuera, de(d.startLocation, g.size) == nil { fuera = true }
                        guard !fuera, let v = de(d.location, g.size) else { return }
                        tantea(v.acotado(rango.lowerBound, rango.upperBound))
                    }
                    .onEnded { _ in fuera = false; tanteo.suelta() })
        }
        .focusable(interactions: .activate)
        .focused($foco)
        .focusEffectDisabled()
        .overlay { if foco { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.hueso, lineWidth: 2) } }
        .onKeyPress(keys: [.upArrow, .rightArrow]) { _ in poco(1) }
        .onKeyPress(keys: [.downArrow, .leftArrow]) { _ in poco(-1) }
        .accessibilityElement()
        .accessibilityLabel(nombre)
        .accessibilityValue(texto)
        .accessibilityAdjustableAction { _ = poco($0 == .increment ? 1 : -1) }
        .onDisappear { tanteo.suelta(); a.suelta() }
    }

    private func tantea(_ v: Double) {
        guard v != tanteo.valor else { return }
        a.tantea(orden(v))
        tanteo.mueve(v) { casa.mandar(a, orden($0)) }
    }

    private func poco(_ s: Double) -> KeyPress.Result {
        let v = ((tanteo.valor ?? valor) + s * paso).acotado(rango.lowerBound, rango.upperBound)
        a.tantea(orden(v))
        tanteo.tecla(v) { casa.mandar(a, orden($0)) }
        return .handled
    }
}

/// What the card says under the name: the state, or what went wrong, with its way out.
struct EstadoFicha: View {
    let a: Aparato
    var tinta: Color = .huesoSuave
    /// The state of a light goes after its brightness, on one line.
    var enLuz = false
    @Environment(Casa.self) private var casa

    var body: some View {
        let _ = cuerpo("EstadoFicha")
        VStack(alignment: .leading, spacing: 1) {
            if !a.e.responde {
                mal("No responde")
            } else if a.pregunta != nil {
                Text(Self.pregunta(a)).foregroundStyle(tinta)
            } else {
                switch a.aviso {
                case .fallo(let t): mal("No ha cambiado").help(t)
                case .duda: mal("No sabemos si ha cambiado")
                case .tarda: Text("Tarda más de lo normal")
                case nil:
                    let t = TextosCasa.estado(a.dibujo, a.e)
                    if enLuz, soloVer {
                        HStack(spacing: 6) { Text(t); ver }
                    } else {
                        if !t.isEmpty { Text(t).fixedSize(horizontal: false, vertical: true) }
                        if soloVer { ver }
                    }
                }
            }
        }
        .foregroundStyle(tinta)
    }

    private var soloVer: Bool { casa.manda && !casa.vieja && a.soloVer }
    private var ver: some View {
        HStack(spacing: 4) { Image(systemName: "eye").font(.system(size: 11, weight: .medium)); Text("Solo ver") }
            .help(a.motivo ?? "")
            .accessibilityElement(children: .combine)
    }

    /// On a lit lamp the pink would not read: the broken arch and the words take the card's ink.
    private func mal(_ t: String) -> some View {
        HStack(spacing: 5) {
            if enLuz, a.e.encendida { Image(systemName: "exclamationmark.triangle").font(.system(size: 11, weight: .semibold)) } else { EstadoIcono(tono: .bad, tam: 13) }
            Text(t).fontWeight(.semibold).foregroundStyle(enLuz && a.e.encendida ? tinta : .error)
        }
        .accessibilityElement(children: .combine)
    }

    static func pregunta(_ a: Aparato) -> String {
        let n = "«\(a.real.nombre)»"
        return switch a.pregunta?.accion {
        case "unlock", "open", "open_cover", "open_valve", "set_cover_position", "set_valve_position": "¿Abrir \(n)?"
        case "alarm_disarm": "¿Desarmar \(n)?"
        case "turn_on" where a.real.dominio == "siren": "¿Hacer sonar \(n)?"
        case "turn_off": "¿Apagar \(n)?"
        default: "¿Cambiar \(n)?"
        }
    }
    static func si(_ a: Aparato) -> String {
        switch a.pregunta?.accion {
        case "unlock", "open", "open_cover", "open_valve", "set_cover_position", "set_valve_position": "Abrir"
        case "alarm_disarm": "Desarmar"
        case "turn_on" where a.real.dominio == "siren": "Hacer sonar"
        case "turn_off": "Apagar"
        default: "Sí"
        }
    }
}

/// «No» first and with the focus: a stray Return never opens a door.
struct SiONo: View {
    let a: Aparato
    @Environment(Casa.self) private var casa
    @FocusState private var enNo: Bool

    var body: some View {
        let _ = cuerpo("SiONo")
        HStack(spacing: 6) {
            Button("No") { a.pregunta = nil }.buttonStyle(PildoraCasa()).focused($enNo).keyboardShortcut(.cancelAction)
            Button(EstadoFicha.si(a)) { if let o = a.pregunta { casa.mandar(a, o, confirmada: true) } }.buttonStyle(PildoraCasa(activo: true))
        }
        .onAppear {
            enNo = true
            AccessibilityNotification.Announcement(EstadoFicha.pregunta(a)).post()
        }
    }
}

/// The «…» of every card: its detail, from the button itself.
struct BotonMas: View {
    let a: Aparato
    var tinta: Color = .huesoSuave
    @Environment(Casa.self) private var casa
    @State private var abierto = false
    @State private var hover = false

    var body: some View {
        let _ = cuerpo("BotonMas")
        let mas = "Más de \(a.real.nombre)" + (casa.sala(a).map { ", \($0)" } ?? "")
        Button { abierto = true } label: {
            Image(systemName: "ellipsis").font(.system(size: 14, weight: .bold)).foregroundStyle(tinta)
                .frame(width: 32, height: 32)
                .background(RoundedRectangle(cornerRadius: 10).strokeBorder(tinta.opacity(hover || abierto ? 0.8 : 0), lineWidth: 1.5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(mas)
        .accessibilityLabel(mas)
        .popover(isPresented: $abierto, arrowEdge: .trailing) { DetalleAparato(a: a) }
    }
}

extension View {
    /// The mark on the card one has just been taken to.
    func marcada(_ id: String, _ casa: Casa, tinta: Color = .hueso) -> some View {
        overlay { if casa.mirada == id { Rectangle().strokeBorder(tinta, lineWidth: 2).allowsHitTesting(false) } }
    }
}
