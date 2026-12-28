import FogarWire
import SwiftUI

/// «Mi vocabulario»: the person's words and corrections, each list with its add form as the first
/// row. `AjustesView` reads them from the gateway.
/// The home's, the same lists over the home's own words.
struct PaginaVocabulario: View {
    let voc: any Lexico
    var cargando = Textos.vocabularioCargando
    var noCarga = Textos.vocabularioNoCarga
    /// The home's serve everyone: a delete asks first.
    var confirma = false

    private func escribe(_ k: WritableKeyPath<Vocabulario.Borrador, String>) -> Binding<String> {
        Binding { voc.borrador[keyPath: k] } set: { voc.borrador[keyPath: k] = $0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            switch voc.estado {
            case .sinPedir, .cargando:
                HStack(spacing: 10) {
                    Giro().frame(width: 14, height: 14).foregroundStyle(Color.huesoSuave)
                    Text(cargando).font(Tipo.cuerpo).suave()
                }
                .accessibilityElement(children: .combine)
                .padding(.leading, 16)
            case .error(let texto):
                Grupo {
                    FilaAjuste(titulo: noCarga, fallo: texto) {
                        Button(Textos.vocabularioReintentar) { Task { await voc.cargar() } }
                            .buttonStyle(Pildora(pequena: true))
                    }
                }
            case .listo:
                lista(Textos.palabrasTitulo, voc.palabras, ("palabra", "palabras"), vacio: Textos.sinPalabras) {
                    AnadirPalabraFila(voc: voc, texto: escribe(\.palabra))
                }
                lista(Textos.reglasTitulo, voc.reglas, ("corrección", "correcciones"), vacio: Textos.sinReglas) {
                    AnadirCorreccionFila(voc: voc, oido: escribe(\.oido), escrito: escribe(\.escrito))
                }
            }
        }
        // A delete the gateway refused is heard as well as seen (in its row).
        .onChange(of: voc.aviso?.texto) { _, t in
            if let t { AccessibilityNotification.Announcement(t).post() }
        }
    }

    private func lista(_ titulo: String, _ filas: [WireVocabularyEntry], _ nombre: (una: String, varias: String), vacio: String,
                       @ViewBuilder anadir: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Cabecera(titulo: titulo, cuenta: filas.isEmpty ? nil : "\(filas.count) \(filas.count == 1 ? nombre.una : nombre.varias)")
            Grupo {
                anadir()
                if filas.isEmpty {
                    Separador()
                    Text(vacio).font(Tipo.cuerpo).suave().modifier(EnFila())
                }
                // The newest first, by the form that adds it.
                ForEach(filas.reversed(), id: \.self) { e in
                    Separador()
                    FilaEntrada(voc: voc, entrada: e, confirma: confirma)
                }
            }
        }
    }
}

/// A word, or what is heard and what is written; whether it was learned; and its ✕.
private struct FilaEntrada: View {
    let voc: any Lexico
    let entrada: WireVocabularyEntry
    let confirma: Bool
    @State private var pregunta = false

    var body: some View {
        let texto = Textos.entrada(entrada) ?? ""
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    if let de = entrada.from, let a = entrada.to {
                        Text(de).foregroundStyle(Color.huesoSuave)
                        Image(systemName: "arrow.right").font(.system(size: 11, weight: .medium)).foregroundStyle(Color.huesoTenue)
                        Text(a).font(Tipo.texto(15, peso: 600)).foregroundStyle(Color.hueso)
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
                    BotonQuitar(etiqueta: "\(Textos.vocabularioBorrar) \(texto)") { if confirma { pregunta = true } else { borrar() } }
                        .confirmationDialog("¿Borrar «\(texto)» del vocabulario del hogar?", isPresented: $pregunta) {
                            Button("Borrar", role: .destructive, action: borrar)
                            Button("Cancelar", role: .cancel) {}
                        } message: { Text("Deja de usarse en los dispositivos de todos.") }
                }
            }
            if let a = voc.aviso, a.kind == entrada.kind, a.id == entrada.id { FraseFallo(texto: a.texto) }
        }
        .modifier(EnFila())
    }

    private func borrar() { Task { await voc.borrar(entrada) } }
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
    let voc: any Lexico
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
    let voc: any Lexico
    @Binding var texto: String
    @State private var error: String?
    @FocusState private var enfocado: Bool

    var body: some View {
        FormularioFila(voc: voc, boton: Textos.anadirPalabraBoton, error: error, anadir: anadir) {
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

/// «Si oye… escribe…», standing on one line from side to side: what it hears waves, what it writes
/// comes out straight.
private struct AnadirCorreccionFila: View {
    let voc: any Lexico
    @Binding var oido: String
    @Binding var escrito: String
    @State private var error: String?
    @FocusState private var enfocaOido: Bool
    @FocusState private var enfocaEscrito: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .bottom, spacing: 0) {
                campo(Textos.reglaOidoEtiqueta, "Si oye…", error ?? Textos.reglaPista, $oido, $enfocaOido) { enfocaEscrito = true }
                    .padding(.leading, 16).background(alignment: .bottom) { linea(enfocaOido) }
                OndaOido().stroke(tinta, style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round))
                    .frame(width: 84, height: 40).accessibilityHidden(true)
                campo(Textos.reglaEscritoEtiqueta, "escribe…", error ?? "", $escrito, $enfocaEscrito, anadir)
                    .background(alignment: .bottom) { linea(enfocaEscrito) }
                Button("Añadir", action: anadir)
                    .buttonStyle(Pildora(pequena: true, ocupado: voc.anadiendo)).fixedSize().disabled(voc.anadiendo)
                    .accessibilityLabel(Textos.anadirReglaBoton)
                    .padding(.leading, 10).padding(.trailing, 16).padding(.bottom, 8)
                    .background(alignment: .bottom) { linea(false) }
            }
            .padding(.top, 8).padding(.bottom, 18)
            if let error { FraseFallo(texto: error).padding(.horizontal, 16).padding(.bottom, 12) }
        }
        .onChange(of: error) { _, e in if let e { AccessibilityNotification.Announcement(e).post() } }
        .onChange(of: oido) { error = nil }
        .onChange(of: escrito) { error = nil }
    }

    private var tinta: Color { error == nil ? .hueso : .error }

    /// Under the field being written, thicker (WCAG 2.4.13: the focus is not only the caret).
    private func linea(_ enfocado: Bool) -> some View {
        Rectangle().fill(tinta).frame(height: enfocado ? 4.4 : 2.4).offset(y: enfocado ? 1 : 0)
    }

    private func campo(_ etiqueta: String, _ pista: String, _ ayuda: String, _ texto: Binding<String>, _ foco: FocusState<Bool>.Binding, _ alEnviar: @escaping () -> Void) -> some View {
        TextField(etiqueta, text: texto, prompt: Text(pista).foregroundStyle(Color.huesoTenue))
            .textFieldStyle(.plain).labelsHidden().autocorrectionDisabled()
            .font(Tipo.texto(16)).foregroundStyle(Color.hueso)
            .focused(foco).onSubmit(alEnviar)
            .frame(maxWidth: .infinity, minHeight: 40)
            .contentShape(Rectangle()).onTapGesture { foco.wrappedValue = true }
            .accessibilityLabel(etiqueta).accessibilityHint(ayuda)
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

/// Three swings that die down, on the line the fields stand on.
private struct OndaOido: Shape {
    nonisolated func path(in r: CGRect) -> Path {
        let y = r.maxY - 1.2, w = (r.width - 8) / 3
        var p = Path(), x = r.minX + 4
        p.move(to: CGPoint(x: r.minX, y: y)); p.addLine(to: CGPoint(x: x, y: y))
        for (alto, baja) in [(19.5, 14.3), (15, 11), (9, 0)] {
            p.addCurve(to: CGPoint(x: x + w * 0.5, y: y), control1: CGPoint(x: x + w * 0.18, y: y - alto), control2: CGPoint(x: x + w * 0.32, y: y - alto))
            p.addCurve(to: CGPoint(x: x + w, y: y), control1: CGPoint(x: x + w * 0.68, y: y + alto), control2: CGPoint(x: x + w * 0.82, y: y + baja))
            x += w
        }
        p.addLine(to: CGPoint(x: r.maxX, y: y))
        return p
    }
}
