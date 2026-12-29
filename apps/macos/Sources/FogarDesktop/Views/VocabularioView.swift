import FogarWire
import SwiftUI

// The notice over the conversation's box; the list is `PaginaVocabulario`, in Ajustes. The rules are in `Vocabulario`; the words are in `TextosVocabulario`.

// MARK: «Aprendido · Deshacer»

/// What the gateway just learned from how the person corrected a dictation, over the box: discreet,
/// never in the way, and gone by itself (the agent drops it after 30 s). Shown once per `seq`.
struct AvisoAprendido: View {
    @Environment(Vocabulario.self) private var voc
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        let _ = cuerpo("AvisoAprendido")
        Group {
            if let a = voc.aprendido {
                // Keyed by its number: a later event is another notice (its state starts again).
                FilaAprendido(aviso: a).id(a.seq).transition(.opacity)
            }
        }
        .animation(reduce ? nil : .easeOut(duration: Medida.base), value: voc.aprendido?.seq)
        // The view holds none (the next notice is new, whatever its number) or another one.
        .onChange(of: voc.seqAprendido) { _, s in voc.avisoCambio(s) }
    }
}

/// One notice: the sentence, «Deshacer», what went wrong with it, and, the first time ever, what
/// this is and where to see it. `AvisoAprendido` keys it by the notice's number, so its state is
/// the notice's and a later event starts a new row (and is announced by `onAppear`).
private struct FilaAprendido: View {
    let aviso: Vocabulario.Aprendido
    @Environment(Vocabulario.self) private var voc
    @Environment(Navegacion.self) private var nav
    /// The first notice ever explains itself once (remembered on this Mac).
    @AppStorage("vocabularioExplicado") private var explicado = false
    /// This notice is that first one: its explanation stays while it is up.
    @State private var explicar = false

    var body: some View {
        let _ = cuerpo("FilaAprendido")
        let deshecho = voc.deshechaSeq == aviso.seq
        let error = voc.errorDeshacer.flatMap { $0.seq == aviso.seq ? $0.texto : nil }
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(deshecho ? Textos.deshecho : aviso.texto)
                    .font(Tipo.texto(14))
                    .foregroundStyle(Color.hueso)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .help(aviso.texto)
                Spacer(minLength: 8)
                if !deshecho {
                    if voc.deshaciendo { Giro().frame(width: 11, height: 11).foregroundStyle(Color.huesoSuave) }
                    Button(Textos.deshacer) { Task { await voc.deshacer() } }
                        .buttonStyle(AccionTexto())
                        .disabled(voc.deshaciendo)
                        .help(Textos.deshacerAyuda)
                        .accessibilityHint(Textos.deshacerAyuda)
                }
            }
            if let error, !deshecho {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    EstadoIcono(tono: .bad, tam: 12)
                    Text(error).font(Tipo.texto(13, peso: 550)).foregroundStyle(Color.error)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
            if explicar && !deshecho {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Textos.aprendidoExplicacion).meta().fixedSize(horizontal: false, vertical: true)
                    Button(Textos.aprendidoAbrir) {
                        nav.abrirAjustes(.vocabulario)
                    }
                    .buttonStyle(EnlaceBoton())
                    .font(Tipo.texto(13))
                }
                .padding(.leading, 22)
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .background(RoundedRectangle(cornerRadius: Medida.radioBloque).fill(Color.piedra))
        .overlay {
            RoundedRectangle(cornerRadius: Medida.radioBloque).strokeBorder(Color.veta, lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Textos.aprendidoEtiqueta)
        .onAppear {
            if !explicado {
                explicar = true
                explicado = true
            }
            AccessibilityNotification.Announcement(aviso.texto).post()
        }
        .onChange(of: deshecho) { _, d in
            if d { AccessibilityNotification.Announcement(Textos.deshecho).post() }
        }
        .onChange(of: error) { _, e in
            if let e { AccessibilityNotification.Announcement(e).post() }
        }
        // «Deshecho» stays a moment, then the notice goes and does not come back.
        .task(id: deshecho) {
            guard deshecho else { return }
            try? await Task.sleep(for: Vocabulario.plazoDeshecho)
            voc.cerrar(aviso.seq)
        }
    }
}
