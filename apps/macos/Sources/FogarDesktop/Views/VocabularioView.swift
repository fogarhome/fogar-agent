import FogarWire
import SwiftUI

// What the person sees of their vocabulary: the notice over the conversation's box and the list in
// Ajustes. The rules are in `Vocabulario`; the words are in `TextosVocabulario`.

// MARK: «Aprendido · Deshacer»

/// What the gateway just learned from how the person corrected a dictation, over the box: discreet,
/// never in the way, and gone by itself (the agent drops it after 30 s). Shown once per `seq`.
struct AvisoAprendido: View {
    @Environment(Vocabulario.self) private var voc
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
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
                        .buttonStyle(.link)
                        .font(Tipo.texto(13))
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
                        nav.verVocabulario = true
                        nav.seccion = .ajustes
                    }
                    .buttonStyle(.link)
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

// MARK: Mi vocabulario (Ajustes)

/// «Mi vocabulario»: the person's words and rules «oído → escrito», with what the gateway learned
/// marked, a delete per row, and a way to add by hand. Read from the gateway each time it is shown.
struct MiVocabulario: View {
    @Environment(Vocabulario.self) private var voc
    @Environment(AgentLink.self) private var link

    var body: some View {
        Bloque(titulo: Textos.vocabularioTitulo) {
            Text(Textos.vocabularioIntro).meta().fixedSize(horizontal: false, vertical: true)
            switch voc.estado {
            case .sinPedir, .cargando:
                HStack(spacing: 10) {
                    Giro().frame(width: 14, height: 14).foregroundStyle(Color.huesoSuave)
                    Text(Textos.vocabularioCargando).font(Tipo.cuerpo).suave()
                }
                .accessibilityElement(children: .combine)
            case .error(let texto):
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    EstadoIcono(tono: .bad, tam: 12)
                    Text(texto).font(Tipo.texto(15, peso: 550)).foregroundStyle(Color.error)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                Button(Textos.vocabularioReintentar) { Task { await voc.cargar() } }
                    .buttonStyle(Pildora(pequena: true))
            case .listo:
                // Another account: new fields, without what was half typed in them (⌘Z included).
                Group { contenido }.id(voc.cuenta)
            }
        }
        // Again when the connection comes back or the account changes (what was shown may be
        // another account's)...
        .task(id: "\(voc.vivo)|\(voc.cuenta)") { await voc.cargar() }
        // ...and when the gateway can answer, if it could not before (signing in takes a moment)...
        .onChange(of: link.state.status?.phase == .ready) { _, lista in
            if lista, voc.estado != .listo { Task { await voc.cargar() } }
        }
        // ...and, without clearing the lists or the fields, when the gateway learns something new.
        .onChange(of: voc.seqAprendido) { _, s in
            if s != nil { Task { await voc.cargar(limpiando: false) } }
        }
        // A delete the gateway refused is heard as well as seen (next to its list).
        .onChange(of: voc.aviso?.texto) { _, t in
            if let t { AccessibilityNotification.Announcement(t).post() }
        }
    }

    @ViewBuilder private var contenido: some View {
        ListaVocabulario(titulo: Textos.palabrasTitulo, ayuda: nil, vacio: Textos.sinPalabras, filas: voc.palabras,
                         error: voc.aviso.flatMap { $0.kind == .term ? $0.texto : nil })
        AnadirPalabra()
        ListaVocabulario(titulo: Textos.reglasTitulo, ayuda: Textos.reglasAyuda, vacio: Textos.sinReglas, filas: voc.reglas,
                         error: voc.aviso.flatMap { $0.kind == .rule ? $0.texto : nil })
            .padding(.top, 8)
        AnadirRegla()
    }
}

private struct ListaVocabulario: View {
    let titulo: String
    let ayuda: String?
    let vacio: String
    let filas: [WireVocabularyEntry]
    /// Why the last delete of one of these rows did not go through.
    let error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(titulo).font(Tipo.etiqueta).foregroundStyle(Color.hueso)
                if let ayuda { Text(ayuda).meta() }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            if filas.isEmpty {
                Text(vacio).font(Tipo.cuerpo).suave()
            } else {
                VStack(spacing: 0) {
                    ForEach(filas, id: \.self) { FilaVocabulario(entrada: $0) }
                }
            }
            if let error {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    EstadoIcono(tono: .bad, tam: 12)
                    Text(error).font(Tipo.texto(15, peso: 550)).foregroundStyle(Color.error)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// A word or a rule: its text, «aprendida» when the gateway learned it, and «Borrar».
private struct FilaVocabulario: View {
    let entrada: WireVocabularyEntry
    @Environment(Vocabulario.self) private var voc

    var body: some View {
        let texto = Textos.entrada(entrada) ?? ""
        let borrando = voc.borrando.contains(entrada)
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(texto)
                .font(Tipo.cuerpo)
                .foregroundStyle(Color.hueso)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(texto)
            if entrada.learned {
                Text(Textos.vocabularioAprendida).meta().fixedSize()
            }
            Spacer(minLength: 8)
            if borrando { Giro().frame(width: 11, height: 11).foregroundStyle(Color.huesoSuave) }
            Button(Textos.vocabularioBorrar) { Task { await voc.borrar(entrada) } }
                .buttonStyle(.link)
                .font(Tipo.texto(13))
                .disabled(borrando)
                .accessibilityLabel("\(Textos.vocabularioBorrar) \(texto)")
        }
        .padding(.vertical, 7)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.veta).frame(height: 1) }
    }
}

/// «Añadir una palabra»: a field and its button; Return adds too. The error shows next to the field.
private struct AnadirPalabra: View {
    @Environment(Vocabulario.self) private var voc
    @State private var texto = ""
    @State private var error: String?
    @FocusState private var enfocado: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Campo(etiqueta: Textos.anadirPalabraEtiqueta, pista: Textos.anadirPalabraPista, error: error, campo: {
                TextField("", text: $texto)
                    .autocorrectionDisabled()
                    .onSubmit(anadir)
            }, enfocado: $enfocado)
            Button(Textos.anadirPalabraBoton) { anadir() }
                .buttonStyle(Pildora(pequena: true, ocupado: voc.anadiendo))
                .disabled(voc.anadiendo)
        }
        .onChange(of: texto) { error = nil }
    }

    private func anadir() {
        Task {
            error = await voc.anadirPalabra(texto)
            if error == nil { texto = "" }
        }
    }
}

/// «Añadir una regla»: what Fogar hears and what it should write instead.
private struct AnadirRegla: View {
    @Environment(Vocabulario.self) private var voc
    @State private var oido = ""
    @State private var escrito = ""
    @State private var error: String?
    @FocusState private var enfocaOido: Bool
    @FocusState private var enfocaEscrito: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Campo(etiqueta: Textos.reglaOidoEtiqueta, pista: Textos.reglaPista, error: nil, campo: {
                TextField("", text: $oido)
                    .autocorrectionDisabled()
                    .onSubmit { enfocaEscrito = true }
            }, enfocado: $enfocaOido)
            Campo(etiqueta: Textos.reglaEscritoEtiqueta, error: error, campo: {
                TextField("", text: $escrito)
                    .autocorrectionDisabled()
                    .onSubmit(anadir)
            }, enfocado: $enfocaEscrito)
            Button(Textos.anadirReglaBoton) { anadir() }
                .buttonStyle(Pildora(pequena: true, ocupado: voc.anadiendo))
                .disabled(voc.anadiendo)
        }
        .onChange(of: oido) { error = nil }
        .onChange(of: escrito) { error = nil }
    }

    private func anadir() {
        Task {
            error = await voc.anadirRegla(oido: oido, escrito: escrito)
            if error == nil {
                oido = ""
                escrito = ""
                enfocaOido = true
            }
        }
    }
}
