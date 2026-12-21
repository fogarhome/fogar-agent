import FogarWire
import SwiftUI

/// A group of a turn's steps, folded where they happened in the reply: name, state, duration and
/// detail on one quiet line each; unfolded, the input and output the agent keeps (asked then).
struct PasosTurno: View {
    let turno: WireTurn
    let pasos: [WireStep]

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(pasos, id: \.step) { p in
                FilaPaso(turno: turno, paso: p)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct FilaPaso: View {
    let turno: WireTurn
    let paso: WireStep
    @Environment(Conversacion.self) private var conv
    @Environment(\.accessibilityReduceMotion) private var reduce
    @State private var abierto = false
    /// `nil` while asking; `.some(nil)`: the agent no longer has them.
    @State private var io: WireStepIo??

    var body: some View {
        let acabado = turno.outcome != nil
        let estado = Pasos.estado(paso, turnoAcabado: acabado)
        let duracion = paso.ms.map(Pasos.duracion)
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(reduce ? nil : .easeOut(duration: Medida.rapido)) { abierto.toggle() }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(abierto ? 90 : 0))
                        .opacity(paso.io ? 1 : 0)
                    icono(acabado: acabado)
                    Text(Pasos.nombre(paso)).font(Tipo.texto(13, peso: 550)).foregroundStyle(Color.huesoSuave)
                    if let d = paso.detail, !d.isEmpty {
                        Text(d).meta().lineLimit(1).truncationMode(.tail)
                    }
                    Spacer(minLength: 8)
                    if paso.state != .done { Text(estado).meta() }
                    if let duracion { Text(duracion).meta().monospacedDigit() }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!paso.io)
            .accessibilityLabel(["Paso", Pasos.nombre(paso), estado, duracion, paso.detail].compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint(paso.io ? (abierto ? "Oculta la entrada y la salida" : "Muestra la entrada y la salida") : "")
            .accessibilityValue(paso.io ? (abierto ? "desplegado" : "plegado") : "")

            if abierto {
                Detalle(io: io, cabecera: paso.detail)
                    .padding(.leading, 17)
                    .transition(.opacity)
                    .task(id: paso.step) {
                        guard io == nil || io == .some(nil) else { return }
                        io = .some(await conv.entradaSalida(turno, paso: paso.step))
                    }
            }
        }
    }

    @ViewBuilder private func icono(acabado: Bool) -> some View {
        switch paso.state {
        case .done: EstadoIcono(tono: .ok, tam: 11)
        case .failed: EstadoIcono(tono: .bad, tam: 11)
        case .running: if acabado { EstadoIcono(tono: .off, tam: 11) } else { Brasa(tam: 6).frame(width: 11) }
        }
    }
}

/// A step's texts as the agent keeps them: plain monospaced text, never Markdown (tool output is
/// not Fogar's words), selectable.
private struct Detalle: View {
    let io: WireStepIo??
    /// The detail already on the header line: shown again only when the header cut it.
    let cabecera: String?

    var body: some View {
        switch io {
        case nil:
            ProgressView().controlSize(.small).accessibilityLabel("Cargando la entrada y la salida")
        case .some(nil):
            Text("Fogar ya no guarda la entrada ni la salida de este paso.").meta()
        case .some(let io?):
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
                .accessibilityLabel("\(titulo): \(texto)")
        }
    }
}
