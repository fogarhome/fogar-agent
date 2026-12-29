import SwiftUI

/// A light: its cloth has the lamp's own colour, and the wire under it is its brightness. A click turns
/// it on or off; dragging along dims it.
struct FichaLuz: View {
    let a: Aparato
    var grande = false
    var ampliada = false

    @Environment(Casa.self) private var casa
    @Environment(\.colorScheme) private var esquema
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var desde: Double?
    @State private var cancelado = false
    @State private var tanteo = Tanteo()
    @State private var hover = false
    @FocusState private var foco: Bool

    static let pie: CGFloat = 63

    var body: some View {
        let _ = cuerpo("FichaLuz")
        let e = a.e, on = e.encendida
        let pano = on ? PanoLuz(e) : nil
        let tinta = pano?.tinta ?? .hueso
        let toca = casa.puede(a, "turn_on") || casa.puede(a, "turn_off")
        let regula = toca && e.regulable && casa.puede(a, "turn_on")
        GeometryReader { g in
            ZStack(alignment: .topLeading) {
                Rectangle().fill(hover && toca && !on ? Color.piedraAlta.opacity(0.75) : Color.noche.opacity(0.5))
                if let pano {
                    Pano(pano: pano, ancho: g.size.width, alto: g.size.height, foco: lugar(g.size)).equatable().transition(.opacity)
                }
                Canvas { ctx, t in dibuja(ctx, t, pano, tinta, toca, regula) }.accessibilityHidden(true)
                if !on { Rectangle().strokeBorder(Color.veta, lineWidth: 0.5) }
                if toca { gesto(g.size, regula) }
                textos(tinta, on).frame(width: g.size.width, height: Self.pie, alignment: .topLeading).offset(y: g.size.height - Self.pie)
                    .allowsHitTesting(a.pregunta != nil)
                if !ampliada { BotonMas(a: a, tinta: on ? tinta : .huesoSuave).padding(6).frame(maxWidth: .infinity, alignment: .trailing) }
                if foco { RoundedRectangle(cornerRadius: 10).strokeBorder(tinta, lineWidth: 2).padding(4).allowsHitTesting(false) }
            }
            .animation(reduce ? nil : .easeOut(duration: 0.2), value: on)
        }
        .clipped()
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .marcada(a.id, casa, tinta: tinta)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(a.real.nombre)
    }

    private func lugar(_ t: CGSize) -> CGPoint { grande ? CGPoint(x: t.width / 2, y: 86) : CGPoint(x: 64, y: a.dibujo == .luz(.tira) ? 58 : 48) }

    // MARK: Drawing

    private func dibuja(_ ctx: GraphicsContext, _ t: CGSize, _ pano: PanoLuz?, _ tinta: Color, _ toca: Bool, _ regula: Bool) {
        guard case .luz(let l) = a.dibujo else { return }
        let nr = !a.e.responde, color = pano == nil ? Color.huesoTenue : tinta, y = t.height - Self.pie
        let lampara = DibujoLampara.de(l)
        let caja = grande ? CGSize(width: 196, height: 150) : CGSize(width: 120, height: min(92, y - 6))
        lampara.pinta(ctx, caja: CGRect(x: grande ? (t.width - caja.width) / 2 : 4, y: lampara.cuelga ? 0 : y - caja.height, width: caja.width, height: caja.height),
                      tinta: color, pano: pano, claro: esquema == .light, tocable: toca, nr: nr)
        var cable = Path()
        cable.move(to: CGPoint(x: nr ? 0 : -4, y: y))
        cable.addLine(to: CGPoint(x: t.width + 4, y: y))
        ctx.stroke(cable, with: .color(color), style: StrokeStyle(lineWidth: 2, dash: nr ? [6, 6] : []))
        guard regula else { return }
        let b = a.e.encendida ? (a.e.brilloPct ?? 0) / 100 : 0, x = 14 + (t.width - 28) * b
        ctx.drawLayer { c in
            c.addFilter(.shadow(color: .black.opacity(0.35), radius: 1.5, y: 2))
            c.fill(UnevenRoundedRectangle(bottomLeadingRadius: 6, bottomTrailingRadius: 6).path(in: CGRect(x: x - 10, y: y, width: 20, height: hover ? 12 : 10)), with: .color(color))
        }
    }

    // MARK: Words

    @ViewBuilder private func textos(_ tinta: Color, _ on: Bool) -> some View {
        let segunda = on ? tinta : .huesoSuave
        if grande {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(a.real.nombre).font(Tipo.texto(17, peso: 650)).foregroundStyle(tinta).lineLimit(1).help(a.real.nombre)
                    if on, a.e.regulable, a.aviso == nil, a.pregunta == nil {
                        if let t = TextosCasa.tono(a.e) { Text(t.prefix(1).uppercased() + t.dropFirst()).font(Tipo.texto(13.5, peso: 500)).foregroundStyle(segunda) }
                    } else { EstadoFicha(a: a, tinta: segunda, enLuz: true).font(Tipo.texto(13.5, peso: 500)) }
                }
                Spacer(minLength: 0)
                if a.pregunta != nil { SiONo(a: a) } else if on, a.e.regulable {
                    Text(TextosCasa.brillo(a.e)).font(Tipo.texto(a.e.brilloPct == nil ? 15 : 34, peso: 300)).tracking(-1).foregroundStyle(tinta).monospacedDigit().lineLimit(1).fixedSize()
                }
            }
            .padding(.leading, 14).padding(.trailing, 14).frame(maxHeight: .infinity)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                if a.pregunta != nil {
                    Text(EstadoFicha.pregunta(a)).font(Tipo.texto(13.5, peso: 600)).foregroundStyle(tinta).lineLimit(1)
                    SiONo(a: a)
                } else {
                    ViewThatFits(in: .horizontal) {
                        Text(a.real.nombre).font(Tipo.texto(15, peso: 650)).lineLimit(1)
                        Text(a.real.nombre).font(Tipo.texto(14, peso: 650)).lineLimit(1)
                        Text(a.real.nombre).font(Tipo.texto(13.5, peso: 650)).lineLimit(2).lineSpacing(-2)
                    }
                    .foregroundStyle(tinta).help(a.real.nombre)
                    EstadoFicha(a: a, tinta: segunda, enLuz: true).font(Tipo.texto(13.5, peso: on ? 500 : 400)).lineLimit(1)
                }
            }
            .padding(.leading, 14).padding(.trailing, 8).padding(.top, 8)
        }
    }

    // MARK: The hand

    private func gesto(_ t: CGSize, _ regula: Bool) -> some View {
        Color.clear.contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { d in
                    guard regula, !cancelado else { return }
                    let dx = d.location.x - d.startLocation.x
                    if desde == nil, abs(dx) < 4 { return }
                    // Out by the top or the bottom changes one's mind; by the sides it is only the end of the wire.
                    guard (0...t.height).contains(d.location.y) else { cancelado = true; tanteo.olvida(); a.suelta(); return }
                    if desde == nil { desde = a.e.encendida ? a.e.brilloPct ?? 0 : 0 }
                    let v = Self.arrastre(desde!, dx, t.width)
                    a.tantea(.brillo(v))
                    tanteo.mueve(v) { casa.mandar(a, .brillo($0)) }
                }
                .onEnded { d in
                    defer { desde = nil; cancelado = false }
                    guard !cancelado else { return }
                    if desde != nil { return tanteo.suelta() }
                    // A drag that was cut is not a click.
                    if !regula || abs(d.location.x - d.startLocation.x) < 4, CGRect(origin: .zero, size: t).contains(d.location) { alterna() }
                })
            .focusable(interactions: .activate)
            .focused($foco)
            .focusEffectDisabled()
            .onKeyPress(keys: [.space, .return]) { _ in alterna(); return .handled }
            .onKeyPress(keys: [.upArrow, .rightArrow]) { _ in regula ? poco(5) : .ignored }
            .onKeyPress(keys: [.downArrow, .leftArrow]) { _ in regula ? poco(-5) : .ignored }
            .accessibilityElement()
            .accessibilityLabel(regula ? "Brillo de \(a.real.nombre)" : a.real.nombre)
            .accessibilityValue(TextosCasa.estado(a.dibujo, a.e))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { alterna() }
            .accessibilityAdjustableAction { if regula { _ = poco($0 == .increment ? 5 : -5) } }
            .onDisappear { tanteo.suelta(); a.suelta(); desde = nil; cancelado = false }
    }

    /// The brightness after dragging `dx` along a wire of a card this wide: never 0, that is turning it off.
    static func arrastre(_ desde: Double, _ dx: CGFloat, _ ancho: CGFloat) -> Double {
        (desde + dx / max(140, ancho - 28) * 100).rounded().acotado(1, 100)
    }

    private func alterna() { tanteo.olvida(); casa.mandar(a, Orden(accion: a.e.encendida ? "turn_off" : "turn_on")) }

    private func poco(_ d: Double) -> KeyPress.Result {
        guard d > 0 || a.e.encendida else { return .handled } // off: down does not light it
        let v = ((a.e.encendida ? a.e.brilloPct ?? 0 : 0) + d).acotado(1, 100)
        a.tantea(.brillo(v))
        tanteo.tecla(v) { casa.mandar(a, .brillo($0)) }
        return .handled
    }

    /// Painted again only if the light or the size changes.
    private struct Pano: View, Equatable {
        let pano: PanoLuz
        let ancho: CGFloat
        let alto: CGFloat
        let foco: CGPoint
        var body: some View {
            let _ = cuerpo("Pano")
            if let i = pano.imagen(ancho: ancho, alto: alto, foco: foco) {
                Image(decorative: i, scale: 1).resizable().interpolation(.high).frame(width: ancho, height: alto)
            }
        }
    }
}

/// A room's lights, edge to edge. What they shed reaches the room around them.
struct ParedLuces: View {
    let ids: [String]
    let grande: Bool
    let ancho: CGFloat
    @Environment(Casa.self) private var casa

    static func alto(_ n: Int, grande: Bool, estrecho: Bool) -> CGFloat {
        CGFloat((Reparto.luces(n, grande: grande, estrecho: estrecho).map { $0.fila + $0.filas }.max() ?? 0) * 150)
    }

    var body: some View {
        let _ = cuerpo("ParedLuces")
        let huecos = Reparto.luces(ids.count, grande: grande, estrecho: ancho < 680)
        let luces = casa.luces(ids)
        let marcos = huecos.map(marco)
        ZStack(alignment: .topLeading) {
            ForEach(Array(zip(luces, marcos)), id: \.0.id) { a, m in
                FichaLuz(a: a, grande: m.height > 150).frame(width: m.width, height: m.height).offset(x: m.minX, y: m.minY)
            }
        }
        .frame(width: ancho, height: marcos.map(\.maxY).max() ?? 0, alignment: .topLeading)
        .clipShape(RoundedRectangle(cornerRadius: Medida.radioBloque))
        .overlay { RoundedRectangle(cornerRadius: Medida.radioBloque).strokeBorder(Color.veta).allowsHitTesting(false) }
        .background { Derrame(luces: luces, marcos: marcos).padding(-150) }
    }

    private func marco(_ h: Reparto.Hueco) -> CGRect {
        let x = (CGFloat(h.x) / 60 * ancho * 2).rounded() / 2, x1 = (CGFloat(h.x + h.ancho) / 60 * ancho * 2).rounded() / 2
        return CGRect(x: x, y: CGFloat(h.fila) * 150, width: x1 - x, height: CGFloat(h.filas) * 150)
    }

    private struct Derrame: View {
        let luces: [Aparato]
        let marcos: [CGRect]
        @Environment(\.colorScheme) private var esquema

        var body: some View {
            let _ = cuerpo("Derrame")
            let vivas = zip(luces, marcos).compactMap { a, m in a.e.encendida ? (PanoLuz(a.e), m) : nil }
            Canvas { ctx, _ in
                ctx.addFilter(.blur(radius: 48))
                for (p, m) in vivas {
                    ctx.fill(Path(m.offsetBy(dx: 150, dy: 150).insetBy(dx: -14, dy: -14)), with: .color(ColorLuz.color(p.color).opacity(p.derrame * (esquema == .light ? 1.4 : 1))))
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}
