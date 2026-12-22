import SwiftUI

/// Voz: dictation from any app, a shortcut for each way to do it, and the way into «Mi vocabulario»
/// (which also serves the chat's dictation, so it is there with this one off).
struct AjustesVoz: View {
    @Binding var enVocabulario: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            if enVocabulario {
                MiVocabulario().padding(.horizontal, 16)
            } else {
                VozBloque().padding(.horizontal, 16)
                Grupo {
                    FilaPagina(titulo: Textos.vocabularioTitulo, detalle: "Nombres y palabras que Fogar aprende de cómo corriges, o que añades tú.") {
                        enVocabulario = true
                    }
                }
            }
        }
    }
}

/// A row that opens a page.
private struct FilaPagina: View {
    let titulo: String
    let detalle: String
    let abrir: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: abrir) {
            FilaAjuste(titulo: titulo, detalle: detalle) {
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.huesoTenue)
            }
            .background(RoundedRectangle(cornerRadius: Medida.radioBloque).fill(hover ? Color.velo : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityLabel(titulo)
        .accessibilityHint(detalle)
    }
}
