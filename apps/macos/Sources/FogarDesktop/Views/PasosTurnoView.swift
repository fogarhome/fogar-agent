import FogarWire
import SwiftUI

/// A group of a turn's steps, folded where they happened in the reply: name, state, duration and
/// detail on one quiet line each; unfolded, the input and output the agent keeps (asked then).
///
/// It carries only what its rows draw from, never the whole turn: the turn's reply grows on every
/// token, and with it the rows' inputs would change; with these, a row whose step did not change
/// keeps equal inputs and SwiftUI skips its body.
struct PasosTurno: View {
    /// The turn as `step_io` names it (`Pasos.turno`).
    let idTurno: String
    /// The turn has its outcome: a step still running never ended.
    let acabado: Bool
    let pasos: [WireStep]

    init(idTurno: String, acabado: Bool, pasos: [WireStep]) {
        self.idTurno = idTurno
        self.acabado = acabado
        self.pasos = pasos
    }

    /// From the turn, as the thread passes it: only its id and whether it finished are kept.
    init(turno: WireTurn, pasos: [WireStep]) {
        self.init(idTurno: Pasos.turno(turno), acabado: turno.outcome != nil, pasos: pasos)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(pasos, id: \.step) { p in
                // Named by turn and step: the thread's rows are by position, and a row's folded
                // state and texts must never pass to another turn's step.
                FilaPaso(entradas: EntradasPaso(idTurno: idTurno, acabado: acabado, paso: p)).id("\(idTurno)#\(p.step)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// What one step row draws from: its turn's id and whether that turn finished, and its own step.
/// Equal while only the turn's reply grows, so the row is skipped then.
struct EntradasPaso: Equatable {
    let idTurno: String
    let acabado: Bool
    let paso: WireStep

    init(idTurno: String, acabado: Bool, paso: WireStep) {
        self.idTurno = idTurno
        self.acabado = acabado
        self.paso = paso
    }

    init(turno: WireTurn, paso: WireStep) {
        self.init(idTurno: Pasos.turno(turno), acabado: turno.outcome != nil, paso: paso)
    }

    /// A turn that `Conversacion.entradaSalida` names exactly as it named the original: it reads
    /// only `Pasos.turno(_:)`, the live run's id or else the history id, which is `idTurno`.
    /// Nothing else of it is read.
    var turnoParaPedir: WireTurn {
        WireTurn(turn_id: idTurno, source: .mine, by_name: nil, by_self: true, reply: "", progress: nil, tool: nil,
                 outcome: nil, error_code: nil, history_id: nil, steps: [])
    }
}

private struct FilaPaso: View {
    // `EntradasPaso`'s fields, stored flat: SwiftUI compares a view's stored values to skip its
    // body, and these are all plain FogarWire or standard values.
    let idTurno: String
    let acabado: Bool
    let paso: WireStep
    @Environment(Conversacion.self) private var conv
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var abierto = false
    @State private var hover = false
    /// `nil` while asking.
    @State private var textos: TextosPaso?

    init(entradas: EntradasPaso) {
        idTurno = entradas.idTurno
        acabado = entradas.acabado
        paso = entradas.paso
    }

    private var entradas: EntradasPaso { EntradasPaso(idTurno: idTurno, acabado: acabado, paso: paso) }

    var body: some View {
        let estado = Pasos.estado(paso, turnoAcabado: acabado)
        let duracion = paso.ms.map(Pasos.duracion)
        let etiqueta = ["Paso", Pasos.nombre(paso), estado, duracion, paso.detail].compactMap { $0 }.joined(separator: ", ")
        VStack(alignment: .leading, spacing: 6) {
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
                        .padding(.horizontal, -6)
                }
                .buttonStyle(.plain)
                .help(abierto ? "Ocultar la entrada y la salida" : "Ver la entrada y la salida")
                .accessibilityLabel(Text(verbatim: etiqueta))
                .accessibilityHint(abierto ? "Oculta la entrada y la salida" : "Muestra la entrada y la salida")
                .accessibilityValue(abierto ? "desplegado" : "plegado")
            } else {
                linea(estado: estado, duracion: duracion)
                    .padding(.horizontal, -6)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: etiqueta))
            }
            if abierto {
                // Under the name: the mark's slot plus its gap.
                Detalle(textos: textos, cabecera: paso.detail)
                    .padding(.leading, 19)
                    .transition(.opacity)
                    // Asked again when the step moves on (a running step gets its output).
                    .task(id: "\(paso.state.rawValue)#\(paso.ms ?? 0)#\(paso.io)") {
                        textos = await conv.entradaSalida(entradas.turnoParaPedir, paso: paso.step)
                    }
            }
        }
    }

    private func linea(estado: String, duracion: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            icono
            Text(Pasos.nombre(paso)).font(Tipo.texto(13, peso: 550)).foregroundStyle(Color.huesoSuave)
            if let d = paso.detail, !d.isEmpty {
                Text(verbatim: d).meta().lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 8)
            if paso.state != .done { Text(estado).meta() }
            if let duracion { Text(duracion).meta().monospacedDigit() }
            // On the right, in a slot every row keeps, so the durations line up; only rows that
            // unfold draw it.
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.huesoSuave)
                .rotationEffect(.degrees(abierto ? 90 : 0))
                .frame(width: 12)
                .opacity(paso.io || abierto ? 1 : 0)
                .accessibilityHidden(true)
        }
        // A 24 pt target, with an inset for the hover fill that the callers pull back.
        .frame(minHeight: 24)
        .padding(.horizontal, 6)
    }

    @ViewBuilder private var icono: some View {
        switch paso.state {
        case .done: EstadoIcono(tono: .ok, tam: 11)
        case .failed: EstadoIcono(tono: .bad, tam: 11)
        case .running:
            if acabado { EstadoIcono(tono: .off, tam: 11) } else { Brasa(tam: 6).frame(width: 11) }
        }
    }
}

/// A step's texts as the agent keeps them: plain monospaced text, never Markdown (tool output is
/// not Fogar's words), selectable.
private struct Detalle: View {
    let textos: TextosPaso?
    /// The detail already on the header line: shown again only when the header cut it.
    let cabecera: String?

    var body: some View {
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
