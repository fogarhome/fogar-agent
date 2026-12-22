import FogarWire
import SwiftUI

/// «Mi vocabulario»: the person's words and corrections, each list with its add form as the first
/// row. `AjustesView` reads them from the gateway.
struct PaginaVocabulario: View {
    @Environment(Vocabulario.self) private var voc

    var body: some View {
        @Bindable var voc = voc
        VStack(alignment: .leading, spacing: 24) {
            switch voc.estado {
            case .sinPedir, .cargando:
                HStack(spacing: 10) {
                    Giro().frame(width: 14, height: 14).foregroundStyle(Color.huesoSuave)
                    Text(Textos.vocabularioCargando).font(Tipo.cuerpo).suave()
                }
                .accessibilityElement(children: .combine)
                .padding(.leading, 16)
            case .error(let texto):
                Grupo {
                    FilaAjuste(titulo: Textos.vocabularioNoCarga, fallo: texto) {
                        Button(Textos.vocabularioReintentar) { Task { await voc.cargar() } }
                            .buttonStyle(Pildora(pequena: true))
                    }
                }
            case .listo:
                lista(Textos.palabrasTitulo, voc.palabras, vacio: Textos.sinPalabras) {
                    AnadirPalabraFila(texto: $voc.borrador.palabra)
                }
                lista(Textos.reglasTitulo, voc.reglas, vacio: Textos.sinReglas) {
                    AnadirCorreccionFila(oido: $voc.borrador.oido, escrito: $voc.borrador.escrito)
                }
            }
        }
        // A delete the gateway refused is heard as well as seen (in its row).
        .onChange(of: voc.aviso?.texto) { _, t in
            if let t { AccessibilityNotification.Announcement(t).post() }
        }
    }

    private func lista(_ titulo: String, _ filas: [WireVocabularyEntry], vacio: String,
                       @ViewBuilder anadir: () -> some View) -> some View {
        Grupo(titulo: titulo) {
            anadir()
            if filas.isEmpty {
                Separador()
                Text(vacio).font(Tipo.cuerpo).suave().modifier(EnFila())
            }
            // The newest first, by the form that adds it.
            ForEach(filas.reversed(), id: \.self) { e in
                Separador()
                FilaEntrada(entrada: e)
            }
        }
    }
}

/// A word, or what is heard and what is written; whether it was learned; and its ✕.
private struct FilaEntrada: View {
    let entrada: WireVocabularyEntry
    @Environment(Vocabulario.self) private var voc

    var body: some View {
        let texto = Textos.entrada(entrada) ?? ""
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    if let de = entrada.from, let a = entrada.to {
                        Text(de).foregroundStyle(Color.huesoSuave)
                        Image(systemName: "arrow.right").font(.system(size: 11, weight: .medium)).foregroundStyle(Color.huesoTenue)
                        Text(a).foregroundStyle(Color.hueso)
                    } else {
                        Text(texto).foregroundStyle(Color.hueso)
                    }
                }
                .font(Tipo.cuerpo)
                .lineLimit(1)
                .help(texto)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(texto)
                .accessibilityAddTraits(.isStaticText)
                Spacer(minLength: 8)
                if entrada.learned { Text(Textos.vocabularioAprendida).meta().fixedSize() }
                if voc.borrando.contains(entrada) {
                    Giro().frame(width: 11, height: 11).foregroundStyle(Color.huesoSuave).frame(width: 26, height: 24)
                } else {
                    BotonQuitar(etiqueta: "\(Textos.vocabularioBorrar) \(texto)") { Task { await voc.borrar(entrada) } }
                }
            }
            if let a = voc.aviso, a.kind == entrada.kind, a.id == entrada.id { FraseFallo(texto: a.texto) }
        }
        .modifier(EnFila())
    }
}

/// A field inside a row. The focus ring is 2 pt (WCAG 2.4.13).
private struct CampoFila: View {
    let etiqueta: String
    let pista: String
    /// What it is for, or what is wrong with it, for VoiceOver.
    var ayuda = ""
    var malo = false
    @Binding var texto: String
    @FocusState.Binding var enfocado: Bool
    let alEnviar: () -> Void

    var body: some View {
        TextField(etiqueta, text: $texto, prompt: Text(pista).foregroundStyle(Color.huesoTenue))
            .textFieldStyle(.plain)
            .labelsHidden()
            .autocorrectionDisabled()
            .font(Tipo.texto(14))
            .foregroundStyle(Color.hueso)
            .focused($enfocado)
            .onSubmit(alEnviar)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 30)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.noche))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(malo ? Color.error : enfocado ? .huesoSuave : .bordeControl, lineWidth: enfocado ? 2 : 1)
            }
            .accessibilityLabel(etiqueta)
            .accessibilityHint(ayuda)
    }
}

/// The add form's row: its fields, «Añadir», and why it could not be added.
private struct FormularioFila<Campos: View>: View {
    @Environment(Vocabulario.self) private var voc
    let boton: String
    let error: String?
    let anadir: () -> Void
    @ViewBuilder let campos: Campos

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                campos
                Button("Añadir", action: anadir)
                    .buttonStyle(Pildora(pequena: true, ocupado: voc.anadiendo))
                    .fixedSize()
                    .disabled(voc.anadiendo)
                    .accessibilityLabel(boton)
            }
            if let error { FraseFallo(texto: error) }
        }
        .modifier(EnFila())
        .onChange(of: error) { _, e in if let e { AccessibilityNotification.Announcement(e).post() } }
    }
}

private func anunciar(_ entrada: String) {
    AccessibilityNotification.Announcement("Añadido: \(entrada)").post()
}

private struct AnadirPalabraFila: View {
    @Environment(Vocabulario.self) private var voc
    @Binding var texto: String
    @State private var error: String?
    @FocusState private var enfocado: Bool

    var body: some View {
        FormularioFila(boton: Textos.anadirPalabraBoton, error: error, anadir: anadir) {
            CampoFila(etiqueta: Textos.anadirPalabraEtiqueta, pista: Textos.anadirPalabraPista,
                      ayuda: error ?? "", malo: error != nil, texto: $texto,
                      enfocado: $enfocado, alEnviar: anadir)
        }
        .onChange(of: texto) { error = nil }
    }

    private func anadir() {
        let (enviado, cuenta) = (texto, voc.cuenta)
        Task {
            error = await voc.anadirPalabra(enviado)
            // Another account meanwhile: nothing to tell it, nor to clear in its fields.
            guard error == nil, voc.cuenta == cuenta else { return }
            anunciar(enviado)
            // Not what was typed while the gateway answered.
            if texto == enviado { texto = "" }
        }
    }
}

/// «Si oye … escribe …».
private struct AnadirCorreccionFila: View {
    @Environment(Vocabulario.self) private var voc
    @Binding var oido: String
    @Binding var escrito: String
    @State private var error: String?
    @FocusState private var enfocaOido: Bool
    @FocusState private var enfocaEscrito: Bool

    var body: some View {
        FormularioFila(boton: Textos.anadirReglaBoton, error: error, anadir: anadir) {
            Text("Si oye").font(Tipo.cuerpo).suave().fixedSize().accessibilityHidden(true)
            CampoFila(etiqueta: Textos.reglaOidoEtiqueta, pista: "mina", ayuda: error ?? Textos.reglaPista, malo: error != nil, texto: $oido, enfocado: $enfocaOido) { enfocaEscrito = true }
            Text("escribe").font(Tipo.cuerpo).suave().fixedSize().accessibilityHidden(true)
            CampoFila(etiqueta: Textos.reglaEscritoEtiqueta, pista: "main", ayuda: error ?? "", malo: error != nil, texto: $escrito, enfocado: $enfocaEscrito, alEnviar: anadir)
        }
        .onChange(of: oido) { error = nil }
        .onChange(of: escrito) { error = nil }
    }

    private func anadir() {
        let (de, a, cuenta) = (oido, escrito, voc.cuenta)
        Task {
            error = await voc.anadirRegla(oido: de, escrito: a)
            // Another account meanwhile: nothing to tell it, nor to clear in its fields.
            guard error == nil, voc.cuenta == cuenta else { return }
            anunciar("\(de) → \(a)")
            guard oido == de, escrito == a else { return }
            oido = ""
            escrito = ""
            if enfocaEscrito { enfocaOido = true }
        }
    }
}
