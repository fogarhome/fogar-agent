import SwiftUI

/// One device, larger, with everything it takes and why something failed.
struct DetalleAparato: View {
    let a: Aparato
    @Environment(Casa.self) private var casa

    var body: some View {
        let _ = cuerpo("DetalleAparato")
        VStack(alignment: .leading, spacing: 0) {
            if a.real.esLuz {
                FichaLuz(a: a, grande: true, ampliada: true).frame(height: 226).clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 10) { barras }.padding(.top, 10)
            } else {
                FichaAparato(a: a, forma: .ampliada)
                    .overlay(alignment: .topLeading) { Text(sala).font(Tipo.texto(13)).foregroundStyle(Color.huesoTenue).padding(14) }
                    .padding([.horizontal, .top], -14)
                VStack(alignment: .leading, spacing: 0) { filas }
            }
            if casa.gestiona, casa.clasificable(a) { DesdeFogar(id: a.id).padding(.top, 10) }
            pie.padding(.top, 8)
        }
        .padding(14)
        .frame(width: a.real.esLuz ? 360 : 410)
        .background(Color.piedra)
        .environment(casa)
    }

    private var sala: String { casa.sala(a) ?? "" }

    // MARK: A light's colour

    @ViewBuilder private var barras: some View {
        let e = a.e, on = e.encendida, puede = on && casa.puede(a, "turn_on"), color = e.enColor
        let (h, s) = e.atr.rgb.map(ColorLuz.tonoViveza) ?? (30, 0.9)
        if e.conBlanco {
            let r = e.rangoKelvin, k = e.atr.kelvin
            Barra(a: a, titulo: "Blanco", texto: !on ? (casa.puede(a, "turn_on") ? "Enciéndela para elegir" : "") : color ? "Sin usar" : k.map { "\(TextosCasa.n($0, decimales: 0)) K, \(ColorLuz.nombre(kelvin: $0))" } ?? "Sin dato",
                  valor: k ?? 3000, rango: r, paso: 100, usada: on && !color && k != nil, activa: puede,
                  colores: (0...12).map { ColorLuz.color(ColorLuz.kelvin(r.lowerBound + (r.upperBound - r.lowerBound) * Double($0) / 12)) }) { .blanco($0, a.real) }
        }
        if e.conColor {
            Barra(a: a, titulo: "Color", texto: color ? ColorLuz.nombre(tono: h).capitalizado : on ? "Sin usar" : "", valor: h, rango: 0...359, paso: 5, usada: color, activa: puede,
                  colores: (0...12).map { srgb(ColorLuz.rgb(tono: Double($0) / 12 * 359, viveza: 0.88)) }) { .color(tono: $0, viveza: color ? max(0.1, s) : 0.88) }
            Barra(a: a, titulo: "Viveza del color", texto: color ? TextosCasa.pct(s * 100) : on ? "Sin usar" : "", valor: s * 100, rango: 10...100, paso: 5, usada: color, activa: puede && color,
                  colores: [srgb(ColorLuz.rgb(tono: h, viveza: 0.1)), srgb(ColorLuz.rgb(tono: h, viveza: 1))]) { .color(tono: h, viveza: $0 / 100) }
        }
    }
    private func srgb(_ c: [Double]) -> Color { Color(.sRGB, red: c[0], green: c[1], blue: c[2]) }

    private struct Barra: View {
        let a: Aparato
        let titulo: String
        let texto: String
        let valor: Double
        let rango: ClosedRange<Double>
        let paso: Double
        let usada: Bool
        let activa: Bool
        let colores: [Color]
        let orden: (Double) -> Orden

        var body: some View {
            let _ = cuerpo("Barra")
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(titulo).font(Tipo.texto(14, peso: 600)).foregroundStyle(Color.hueso)
                    Spacer()
                    Text(texto).font(Tipo.texto(14)).foregroundStyle(Color.huesoSuave).monospacedDigit()
                }
                GeometryReader { g in
                    let x = 7 + (valor - rango.lowerBound) / (rango.upperBound - rango.lowerBound) * (g.size.width - 14)
                    RoundedRectangle(cornerRadius: 10).fill(LinearGradient(colors: colores, startPoint: .leading, endPoint: .trailing))
                        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.bordeControl.opacity(0.6)) }
                        .saturation(activa ? 1 : 0).opacity(activa ? 1 : 0.35)
                    if usada {
                        Capsule().fill(.white).overlay { Capsule().strokeBorder(Pincel.noche, lineWidth: 3) }.background { Capsule().stroke(.white, lineWidth: 3) }
                            .frame(width: 14, height: 28).position(x: x.acotado(7, max(7, g.size.width - 7)), y: 14)
                    }
                    if activa {
                        Mando(a: a, nombre: titulo, texto: texto, valor: valor, rango: rango, paso: paso,
                              de: { p, s in rango.lowerBound + ((p.x - 7) / (s.width - 14)).acotado(0, 1) * (rango.upperBound - rango.lowerBound) }, orden: orden)
                    }
                }
                .frame(height: 28)
            }
        }
    }

    // MARK: The other kinds

    @ViewBuilder private var filas: some View {
        let e = a.e
        if e.responde {
            switch a.dibujo {
            case .clima:
                if casa.puede(a, "set_hvac_mode") {
                    Fila("Modo") { ForEach(BotonesAparato.modos(e), id: \.self) { m in
                        Button(TextosCasa.modoClima(m)) { if e.estado != m { casa.mandar(a, .modoClima(m)) } }.buttonStyle(PildoraCasa(activo: e.estado == m)).accessibilityAddTraits(e.estado == m ? .isSelected : [])
                    } }
                }
                if let t = e.atr.temperatura, e.encendida {
                    Fila("Poner a") {
                        let p = e.pasoTemperatura, si = casa.puede(a, "set_temperature")
                        if si { BotonCasa(titulo: "Bajar", icono: "minus", lado: 28) { casa.mandar(a, .temperatura(t - p, a.real)) } }
                        dato(TextosCasa.grados(t))
                        if si { BotonCasa(titulo: "Subir", icono: "plus", lado: 28) { casa.mandar(a, .temperatura(t + p, a.real)) } }
                    }
                }
                if let t = e.atr.temperaturaAhora { Fila("Ahora") { dato(TextosCasa.grados(t)) } }
                let r = e.rangoTemperatura
                Fila("Admite") { Text("de \(TextosCasa.n(r.lowerBound)) a \(TextosCasa.grados(r.upperBound)), de \(TextosCasa.n(e.pasoTemperatura)) en \(TextosCasa.n(e.pasoTemperatura))").foregroundStyle(Color.huesoSuave) }
            case .persiana:
                if casa.puede(a, "set_cover_position") {
                    Fila("Dejarla") { ForEach([(0.0, "Cerrada"), (25, "25 %"), (50, "A medias"), (75, "75 %"), (100, "Abierta")], id: \.0) { p, t in
                        Button(t) { casa.mandar(a, .posicion(p)) }.buttonStyle(PildoraCasa(activo: e.atr.posicion == p))
                    } }
                }
            case .tele, .altavoz:
                if e.encendida, let v = e.atr.volumen { ajuste("Volumen", v * 100, "volume_set") { .volumen($0) } }
            case .ventilador:
                if let v = e.atr.porcentaje { ajuste("Velocidad", e.encendida ? v : 0, "set_percentage") { .velocidad($0) } }
            case .alarma:
                EmptyView()
            default: EmptyView()
            }
        }
    }

    private func ajuste(_ t: String, _ v: Double, _ accion: String, _ o: @escaping (Double) -> Orden) -> some View {
        Fila(t) {
            let si = casa.puede(a, accion)
            if si { BotonCasa(titulo: "Bajar", icono: "minus", lado: 28) { casa.mandar(a, o(v - 5)) } }
            dato(TextosCasa.pct(v))
            if si { BotonCasa(titulo: "Subir", icono: "plus", lado: 28) { casa.mandar(a, o(v + 5)) } }
        }
    }
    private func dato(_ t: String) -> some View { Text(t).fontWeight(.semibold).foregroundStyle(Color.hueso).monospacedDigit().frame(minWidth: 58) }

    private struct Fila<C: View>: View {
        let titulo: String
        let contenido: C
        init(_ t: String, @ViewBuilder _ c: () -> C) { titulo = t; contenido = c() }
        var body: some View {
            let _ = cuerpo("Fila")
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(titulo).foregroundStyle(Color.huesoSuave).frame(width: 74, alignment: .leading)
                EnLineas(hueco: 6) { contenido }
            }
            .font(Tipo.texto(14)).padding(.vertical, 6)
        }
    }

    @ViewBuilder private var pie: some View {
        VStack(alignment: .leading, spacing: 6) {
            if case .fallo(let t)? = a.aviso { Text(t).foregroundStyle(Color.hueso) }
            if a.aviso == .duda { Text("La casa no ha contestado a tiempo: mira cómo ha quedado antes de repetirlo.").foregroundStyle(Color.hueso) }
            if a.real.esLuz, a.aviso != nil, a.aviso != .tarda, a.puedeRepetir { Button("Probar otra vez") { casa.repetir(a) }.buttonStyle(AccionTexto()) }
            if !a.real.responde { Text("Home Assistant no recibe nada de este aparato. Mira si tiene corriente, pila o red.").foregroundStyle(Color.huesoSuave) }
            // «Desde Fogar» has just said it.
            if casa.manda, !casa.vieja, !(casa.gestiona && casa.politicas?.modo(a.id) == .intocable), let m = a.motivo { Text(m).foregroundStyle(Color.huesoSuave) }
            if let d = [a.real.esLuz ? casa.sala(a) : nil, TextosCasa.desde(a.real)].compactMap(\.self).joined(separator: " · ").siHay { Text(d).foregroundStyle(Color.huesoTenue) }
        }
        .font(Tipo.texto(13)).fixedSize(horizontal: false, vertical: true)
    }
}

private extension String {
    var capitalizado: String { prefix(1).uppercased() + dropFirst() }
    var siHay: String? { isEmpty ? nil : self }
}

/// Pieces one after another, going down when they do not fit.
struct EnLineas: Layout {
    var hueco: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { coloca(proposal.width ?? .infinity, subviews).0 }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (v, p) in zip(subviews, coloca(b.width, subviews).1) { v.place(at: CGPoint(x: b.minX + p.x, y: b.minY + p.y), proposal: .unspecified) }
    }
    private func coloca(_ ancho: CGFloat, _ s: Subviews) -> (CGSize, [CGPoint]) {
        var x: CGFloat = 0, y: CGFloat = 0, alto: CGFloat = 0, mayor: CGFloat = 0
        let t = s.map { $0.sizeThatFits(.unspecified) }
        let linea = t.map(\.height).max() ?? 0
        let puntos = t.map { t -> CGPoint in
            if x > 0, x + t.width > ancho { x = 0; y += linea + hueco }
            defer { x += t.width + hueco; mayor = max(mayor, x - hueco); alto = y + linea }
            return CGPoint(x: x, y: y + (linea - t.height) / 2)
        }
        return (CGSize(width: mayor, height: alto), puntos)
    }
}
