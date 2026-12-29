import FogarWire
import SwiftUI

extension EnvironmentValues {
    /// This chat waits for a permission: Fogar is stopped, so nothing in it burns.
    @Entry var esperaPermiso = false
    @Entry var hilo = MedidaHilo(x: 18, ancho: 30)
}

/// Where the line runs in a step's row, and the room it takes before the name.
struct MedidaHilo: Equatable {
    let x: CGFloat
    let ancho: CGFloat
}

/// A group of a turn's steps, where they happened in the reply, hanging from Fogar's line: name,
/// state, duration and detail on one quiet row each; unfolded, the input and output the agent keeps
/// (asked then). Many done in a row are one row until they are asked for.
struct PasosTurno: View {
    // Never the whole turn: its reply grows with every token, and each would draw the steps again.
    let idTurno: String
    let fin: WireOutcome?
    let pasos: [WireStep]
    /// Folded runs the person opened, by their first step.
    @State private var abiertos: Set<UInt32> = []

    var body: some View {
        let _ = cuerpo("PasosTurno")
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Pasos.filas(pasos), id: \.first?.step) { tramo in
                if tramo.count > 1, let n = tramo.first?.step, !abiertos.contains(n) {
                    PasosHechos(pasos: tramo, abiertos: $abiertos).id("\(idTurno)#\(n)+")
                } else {
                    ForEach(tramo, id: \.step) { p in
                        // Named by turn and step: the thread's rows are by position, and a row's folded
                        // state and texts must never pass to another turn's step.
                        FilaPaso(idTurno: idTurno, fin: fin, paso: p).id("\(idTurno)#\(p.step)")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension PasosTurno {
    init(turno: WireTurn, pasos: [WireStep]) {
        self.init(idTurno: Pasos.turno(turno), fin: turno.outcome, pasos: pasos)
    }
}

/// «7 pasos hechos»: a run of them in one row; a click shows each.
private struct PasosHechos: View {
    let pasos: [WireStep]
    /// A binding: a closure would capture the whole group, which changes with every step.
    @Binding var abiertos: Set<UInt32>
    @Environment(\.hilo) private var hilo
    @State private var hover = false

    var body: some View {
        let _ = cuerpo("PasosHechos")
        let ms = pasos.compactMap(\.ms)
        // A total only when every step has its own.
        let total = ms.count == pasos.count ? Pasos.duracion(ms.reduce(0) { $0 &+ $1 }) : nil
        Button {
            if let n = pasos.first?.step { abiertos.insert(n) }
        } label: {
            HStack(spacing: 8) {
                HiloPaso(signo: .hechos).frame(width: hilo.ancho)
                Text("\(pasos.count) pasos hechos").font(Tipo.texto(13, peso: 550)).foregroundStyle(Color.huesoSuave)
                Spacer(minLength: 8)
                if let total { Text(total).meta().monospacedDigit() }
                Galon(abierto: false)
            }
            .padding(.trailing, 6)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 6).fill(hover ? Color.velo : .clear))
            .contentShape(Rectangle())
            .onHover { hover = $0 }
        }
        .buttonStyle(.plain)
        .help("Ver cada paso")
        .accessibilityLabel(["\(pasos.count) pasos hechos", total].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint("Muestra cada paso")
    }
}

/// On the right, in a slot every row keeps, so the durations line up.
private struct Galon: View {
    let abierto: Bool
    var body: some View {
        let _ = cuerpo("Galon")
        Image(systemName: "chevron.right")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Color.huesoSuave)
            .rotationEffect(.degrees(abierto ? 90 : 0))
            .frame(width: 12)
            .accessibilityHidden(true)
    }
}

/// The line beside a step (the prototype's): a loop tied for one done, two small ones for many, a
/// cut in pink for one that failed, dashes for one left halfway, the ember for the one running.
private struct HiloPaso: View {
    enum Signo { case hecho, hechos, fallo, cortado, marcha, espera }
    let signo: Signo
    @Environment(\.hilo) private var hilo

    var body: some View {
        let _ = cuerpo("HiloPaso")
        Canvas { ctx, size in
            let x = hilo.x, y = CGFloat(14), f = size.height
            func p(_ dx: CGFloat, _ dy: CGFloat) -> CGPoint { .init(x: x + dx, y: y + dy) }
            func traza(_ c: Color, _ ancho: CGFloat = 1.6, dash: [CGFloat] = [], _ dibujo: (inout Path) -> Void) {
                var q = Path()
                dibujo(&q)
                ctx.stroke(q, with: .color(c), style: .init(lineWidth: ancho, lineCap: .round, lineJoin: .round, dash: dash))
            }
            func nudo(_ q: inout Path, _ dy: CGFloat, _ k: CGFloat) {
                q.addLine(to: p(0, dy - 10 * k))
                q.addCurve(to: p(11 * k, dy), control1: p(0, dy + 3 * k), control2: p(11 * k, dy + 8 * k))
                q.addCurve(to: p(0, dy + 10 * k), control1: p(11 * k, dy - 8 * k), control2: p(0, dy - 3 * k))
            }
            switch signo {
            case .hecho:
                traza(.hueso) { $0.move(to: p(0, -14)); nudo(&$0, 0, 1); $0.addLine(to: .init(x: x, y: f)) }
            case .hechos:
                traza(.hueso) {
                    $0.move(to: p(0, -14)); nudo(&$0, -6, 0.6); nudo(&$0, 6, 0.6); $0.addLine(to: .init(x: x, y: f))
                }
            case .fallo:
                traza(.hueso) { $0.move(to: p(0, -14)); $0.addLine(to: p(0, -7)) }
                traza(.error, 2) {
                    $0.move(to: p(-5, -1)); $0.addLine(to: p(5, -6))
                    $0.move(to: p(-5, 5)); $0.addLine(to: p(5, 0))
                }
                traza(.hueso) { $0.move(to: p(0, 9)); $0.addLine(to: .init(x: x, y: f)) }
            case .cortado:
                traza(.huesoTenue, dash: [4, 5]) { $0.move(to: p(0, -14)); $0.addLine(to: p(0, -1)) }
                traza(.huesoTenue) { $0.move(to: p(-5, 1)); $0.addLine(to: p(5, 1)) }
            case .marcha, .espera:
                let c = signo == .marcha ? Color.llama : .hueso
                traza(c, 2.4) { $0.move(to: p(0, -14)); $0.addLine(to: .init(x: x, y: f)) }
                ctx.fill(Path(ellipseIn: .init(x: x - 8, y: y - 8, width: 16, height: 16)), with: .color(.noche))
                ctx.fill(Path(ellipseIn: .init(x: x - 5, y: y - 5, width: 10, height: 10)), with: .color(c))
            }
        }
        .accessibilityHidden(true)
    }
}

private struct FilaPaso: View {
    let idTurno: String
    let fin: WireOutcome?
    let paso: WireStep
    @Environment(Conversacion.self) private var conv
    @Environment(\.accessibilityReduceMotion) private var reduce
    @Environment(\.esperaPermiso) private var espera
    @Environment(\.hilo) private var hilo
    @State private var abierto = false
    @State private var hover = false
    /// `nil` while asking.
    @State private var textos: TextosPaso?

    var body: some View {
        let _ = cuerpo("FilaPaso")
        let estado = signo == .espera ? "en espera" : Pasos.estado(paso, fin: fin)
        let duracion = paso.ms.map(Pasos.duracion)
        let etiqueta = ["Paso", Pasos.nombre(paso), estado, duracion, paso.detail].compactMap { $0 }.joined(separator: ", ")
        VStack(alignment: .leading, spacing: 0) {
            // A button only when there is something to unfold (or to fold back: an open row
            // whose texts the agent shed still folds).
            if paso.io || abierto {
                Button {
                    withAnimation(reduce ? nil : .easeOut(duration: Medida.rapido)) { abierto.toggle() }
                } label: {
                    linea(estado: estado, duracion: duracion)
                        .background(RoundedRectangle(cornerRadius: 6).fill(hover ? Color.velo : .clear))
                        .contentShape(Rectangle())
                        .onHover { hover = $0 }
                }
                .buttonStyle(.plain)
                .help(abierto ? "Ocultar la entrada y la salida" : "Ver la entrada y la salida")
                .accessibilityLabel(Text(verbatim: etiqueta))
                .accessibilityHint(abierto ? "Oculta la entrada y la salida" : "Muestra la entrada y la salida")
                .accessibilityValue(abierto ? "desplegado" : "plegado")
            } else {
                linea(estado: estado, duracion: duracion)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: etiqueta))
            }
            if abierto {
                // Under the name; the line goes on beside it.
                Detalle(textos: textos, cabecera: paso.detail)
                    .padding(.leading, hilo.ancho + 8)
                    .padding(.top, 2)
                    .padding(.bottom, 10)
                    .background(alignment: .leading) {
                        if signo != .cortado {
                            Rectangle().fill(signo == .marcha ? Color.llama : Color.hueso)
                                .frame(width: 1.6)
                                .padding(.leading, hilo.x - 0.8)
                        }
                    }
                    .transition(.opacity)
                    // Asked again when the step moves on (a running step gets its output).
                    .task(id: "\(paso.state.rawValue)#\(paso.ms ?? 0)#\(paso.io)") {
                        textos = await conv.entradaSalida(idTurno, paso: paso.step)
                    }
            }
        }
    }

    private var signo: HiloPaso.Signo {
        switch paso.state {
        case .done: .hecho
        case .failed: .fallo
        case .running: fin != nil ? .cortado : espera ? .espera : .marcha
        }
    }

    private func linea(estado: String, duracion: String?) -> some View {
        let fallo = paso.state == .failed, marcha = signo == .marcha || signo == .espera
        return HStack(spacing: 8) {
            HiloPaso(signo: signo).frame(width: hilo.ancho)
            Text(Pasos.nombre(paso)).font(Tipo.texto(13, peso: marcha ? 650 : 550))
                .foregroundStyle(fallo ? Color.error : marcha ? Color.hueso : Color.huesoSuave)
                .lineLimit(1)
            if let d = paso.detail, !d.isEmpty {
                Text(verbatim: d).meta().lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 8)
            if paso.state != .done {
                Text(estado).font(Tipo.texto(13, peso: fallo || marcha ? 550 : 400))
                    .foregroundStyle(fallo ? Color.error : marcha ? Color.hueso : Color.huesoTenue)
                    .fixedSize()
            }
            if let duracion { Text(duracion).meta().monospacedDigit().fixedSize() }
            // Only rows that unfold draw it.
            Galon(abierto: abierto).opacity(paso.io || abierto ? 1 : 0)
        }
        .padding(.trailing, 6)
        .frame(height: 28)
    }
}

/// A step's texts as the agent keeps them: plain monospaced text, never Markdown (tool output is
/// not Fogar's words), selectable.
private struct Detalle: View {
    let textos: TextosPaso?
    /// The detail already on the header line: shown again only when the header cut it.
    let cabecera: String?

    var body: some View {
        let _ = cuerpo("Detalle")
        switch textos {
        case nil:
            ProgressView().controlSize(.small).accessibilityLabel("Cargando la entrada y la salida")
        case .sinTextos?:
            Text("Fogar ya no guarda la entrada ni la salida de este paso.").meta()
        case .fallo?:
            Text("No se pudo pedir la entrada y la salida. Pliega y despliega para intentarlo otra vez.").meta()
        case .textos(let io)?:
            VStack(alignment: .leading, spacing: 8) {
                if let d = io.detail, !d.isEmpty, d != cabecera { bloque("Detalle", d) }
                if let e = io.input, !e.isEmpty { bloque("Entrada", e) }
                if let s = io.output, !s.isEmpty { bloque("Salida", s) }
                if io.cut { Text("Recortado: Fogar solo guarda el principio.").meta() }
            }
        }
    }

    private func bloque(_ titulo: String, _ texto: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(titulo).font(Tipo.texto(12, peso: 550)).foregroundStyle(Color.huesoTenue)
            Text(verbatim: texto)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Color.hueso)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: Medida.radioChip).fill(Color.noche))
                .accessibilityLabel(Text(verbatim: "\(titulo): \(texto)"))
        }
    }
}
