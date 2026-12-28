import FogarWire
import SwiftUI

/// Mi vocabulario: read on entering, and again when the connection comes back or the account
/// changes (what was shown may be another account's).
struct AjustesMiVocabulario: View {
    @Environment(Vocabulario.self) private var voc
    @Environment(AgentLink.self) private var link
    /// Whoever cares for the home sees its words too.
    @State private var hogar: VocabularioHogar?

    private struct Clave: Equatable { let puede, lista: Bool; let cuenta: Int }

    var body: some View {
        Pagina(titulo: Textos.vocabularioTitulo) {
            // Another account: new fields, without what was half typed in them (⌘Z included).
            if hogar != nil { apartado("Lo mío", nil) }
            PaginaVocabulario(voc: voc).id(voc.cuenta)
            if let hogar {
                apartado("Del hogar", "Lo usan los dispositivos del hogar y se suma a lo de cada persona.").padding(.top, 10)
                PaginaVocabulario(voc: hogar, cargando: "Cargando el vocabulario del hogar…", noCarga: "No se ha podido cargar el vocabulario del hogar", confirma: true).id(ObjectIdentifier(hogar))
            }
        }
        .task(id: Clave(puede: link.puede("settings"), lista: link.state.status?.phase == .ready, cuenta: voc.cuenta)) {
            guard link.state.status?.phase == .ready else { return } // what was read stays through an outage
            guard link.puede("settings") else { return hogar = nil }
            let h = hogar?.cuenta == voc.cuenta ? hogar! : VocabularioHogar(link.pasarela, cuenta: voc.cuenta)
            hogar = h
            await h.cargar()
        }
        // Another account: nothing of the one before, not even while it signs in.
        .onChange(of: voc.cuenta) { hogar = nil }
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

    private func apartado(_ titulo: String, _ nota: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(titulo).font(Tipo.texto(20, peso: 350)).foregroundStyle(Color.hueso).accessibilityAddTraits(.isHeader)
            if let nota { Text(nota).meta() }
        }
        .padding(.leading, 16)
    }
}
