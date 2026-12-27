import FogarWire
import SwiftUI

/// Mi vocabulario: read on entering, and again when the connection comes back or the account
/// changes (what was shown may be another account's).
struct AjustesMiVocabulario: View {
    @Environment(Vocabulario.self) private var voc
    @Environment(AgentLink.self) private var link

    var body: some View {
        Pagina(titulo: Textos.vocabularioTitulo) {
            // Another account: new fields, without what was half typed in them (⌘Z included).
            PaginaVocabulario().id(voc.cuenta)
        }
        .task(id: "\(voc.vivo)|\(voc.cuenta)") { await voc.cargar() }
        // And when the gateway can answer, if it could not before (signing in takes a moment).
        .onChange(of: link.state.status?.phase == .ready) { _, lista in
            if lista, voc.estado != .listo { Task { await voc.cargar() } }
        }
        // And, without clearing the lists or the fields, when the gateway learns something new.
        .onChange(of: voc.seqAprendido) { _, s in
            if s != nil { Task { await voc.cargar(limpiando: false) } }
        }
    }
}
