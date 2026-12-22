import AppKit
import SwiftUI

/// Voz: dictation from any app, a shortcut for each way to do it, and the way into «Mi vocabulario»
/// (which also serves the chat's dictation, so it is there with this one off).
struct AjustesVoz: View {
    @Environment(Vocabulario.self) private var voc
    @Binding var enVocabulario: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            if enVocabulario {
                // Another account: new fields, without what was half typed in them (⌘Z included).
                PaginaVocabulario().id(voc.cuenta)
            } else {
                DictadoBloque()
                Grupo {
                    FilaPagina(titulo: Textos.vocabularioTitulo, detalle: Textos.vocabularioIntro,
                               resumen: voc.estado == .listo ? Textos.vocabularioResumen(palabras: voc.palabras.count, correcciones: voc.reglas.count) : nil) {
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
    let resumen: String?
    let abrir: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: abrir) {
            FilaAjuste(titulo: titulo, detalle: detalle) {
                if let resumen { Text(resumen).meta().fixedSize() }
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.huesoTenue)
            }
            .background(RoundedRectangle(cornerRadius: Medida.radioBloque).fill(hover ? Color.velo : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityLabel([titulo, resumen].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint(detalle)
    }
}

private struct DictadoBloque: View {
    @Environment(DictadoSistema.self) private var dictado

    var body: some View {
        Group {
            Grupo {
                FilaInterruptor(titulo: "Dictar en cualquier app",
                                detalle: "Fogar escribe donde tengas el cursor y lo copia al portapapeles.",
                                fuerte: true,
                                encendido: Binding(get: { dictado.encendido }, set: { dictado.encender($0) }))
                if dictado.encendido {
                    if !dictado.confiada {
                        permiso("Falta el permiso de Accesibilidad",
                                dictado.haySueltas ? "Sin él, Fogar solo copia el texto y no oye una tecla sola, como 🌐 fn."
                                    : "Sin él, Fogar solo copia el texto: no puede pegarlo.",
                                boton: "Dar permiso…", variante: .principal,
                                url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                    }
                    if dictado.fnOcupada {
                        permiso("macOS también usa la tecla 🌐", "En Teclado, pon «Pulsar 🌐 para» en «No hacer nada».",
                                boton: "Abrir Teclado…", variante: .discreto,
                                url: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")
                    }
                }
            }
            if dictado.encendido {
                Grupo(titulo: "Atajos", pie: "Una tecla sola, como 🌐 fn, también vale con dos toques: púlsala dos veces al elegir el atajo. Quita el atajo de la forma que no uses. Esc cancela el dictado. Ninguno dura más de 5 minutos.") {
                    ForEach(ModoDictado.allCases, id: \.self) { m in
                        if m != ModoDictado.allCases.first { Separador() }
                        FilaAtajoTeclas(modo: m)
                    }
                    if dictado.atajos[.hastaCallar] != nil { silencio }
                }
            }
        }
        // Leaving while a shortcut is being read must not leave the others off.
        .onDisappear { dictado.dejarDeLeer() }
    }

    @ViewBuilder private func permiso(_ titulo: String, _ detalle: String, boton: String, variante: Pildora.Variante, url: String) -> some View {
        Separador()
        FilaAjuste(titulo: titulo, detalle: detalle) {
            Button(boton) { if let u = URL(string: url) { NSWorkspace.shared.open(u) } }
                .buttonStyle(Pildora(variante: variante, pequena: true))
        }
    }

    /// Part of «Hasta que te calles», the last way: no line between them.
    private var silencio: some View {
        HStack {
            Text("Silencio para terminar").font(Tipo.texto(14)).foregroundStyle(Color.huesoSuave).accessibilityHidden(true)
            Spacer(minLength: 16)
            Picker("Silencio para terminar", selection: Binding(get: { dictado.silencio }, set: { dictado.esperarSilencio($0) })) {
                ForEach(DictadoSistema.silencios, id: \.self) { ms in
                    Text("\((Double(ms) / 1000).formatted(.number.locale(Locale(identifier: "es")))) s").tag(ms)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }
}

/// A way to dictate and its shortcut: the keys themselves are the button that changes it.
private struct FilaAtajoTeclas: View {
    @Environment(DictadoSistema.self) private var dictado
    let modo: ModoDictado

    var body: some View {
        let atajo = dictado.atajos[modo]
        let leyendo = dictado.leyendo == modo
        FilaAjuste(titulo: modo.titulo, detalle: modo.explicacion,
             fallo: leyendo ? dictado.problema : dictado.rechazados.contains(modo) ? "macOS no ha aceptado este atajo. Elige otro." : nil) {
            HStack(spacing: 4) {
                // One button in its three states, so changing the shortcut does not lose the focus.
                Button { if leyendo { dictado.dejarDeLeer() } else { dictado.leer(modo) } } label: {
                    if leyendo { Text("Pulsa las teclas…") } else if let atajo { Teclas(teclas: atajo.teclas) } else { Text("Añadir atajo") }
                }
                .buttonStyle(BotonAtajo(aspecto: leyendo ? .leyendo : atajo == nil ? .vacio : .teclas))
                .help(leyendo ? "Cancelar" : atajo == nil ? "" : "Cambiar el atajo")
                .accessibilityLabel(leyendo ? "Pulsa las teclas para «\(modo.titulo)»"
                                    : atajo.map { "\($0.nombre), atajo de «\(modo.titulo)»" } ?? "Añadir atajo a «\(modo.titulo)»")
                .accessibilityHint(leyendo ? "Cancela" : atajo == nil ? "" : "Cambia el atajo")
                if leyendo || atajo != nil {
                    BotonQuitar(etiqueta: leyendo ? "Cancelar" : "Quitar el atajo de «\(modo.titulo)»") {
                        if leyendo { dictado.dejarDeLeer() } else { dictado.cambiar(modo, nil) }
                    }
                }
            }
            .fixedSize()
        }
    }
}

private struct BotonAtajo: ButtonStyle {
    /// `leyendo`: the keyboard is being read right now, so it has the flame's edge, as while recording.
    enum Aspecto { case teclas, vacio, leyendo }
    let aspecto: Aspecto
    @State private var hover = false

    func makeBody(configuration: Configuration) -> some View {
        let fondo = configuration.isPressed ? Color.veloPulsado : hover ? .veloAlto : aspecto == .vacio ? .velo : .clear
        let forma = RoundedRectangle(cornerRadius: aspecto == .vacio ? 16 : 7)
        configuration.label
            .font(Tipo.texto(aspecto == .vacio ? 14 : 13, peso: 550)).foregroundStyle(Color.hueso)
            .padding(.horizontal, aspecto == .teclas ? 3 : aspecto == .vacio ? 14 : 12)
            .frame(minHeight: 32)
            .background(forma.fill(fondo))
            .overlay(forma.strokeBorder(aspecto == .leyendo ? Color.llama : .clear, lineWidth: 1.5))
            .contentShape(forma)
            .onHover { hover = $0 }
    }
}

/// A shortcut drawn as its keys.
private struct Teclas: View {
    let teclas: [String]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(teclas.enumerated()), id: \.offset) { _, t in
                HStack(spacing: 5) {
                    if t.hasPrefix("🌐") {
                        Image(systemName: "globe").font(.system(size: 12))
                        Text("fn")
                    } else {
                        Text(t)
                    }
                }
                .font(Tipo.texto(13, peso: 550))
                .foregroundStyle(Color.hueso)
                .padding(.horizontal, 8)
                .frame(minWidth: 28, minHeight: 26)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.piedraAlta))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.bordeControl, lineWidth: 1))
            }
        }
    }
}

extension AtajoDictado {
    /// `nombre`, key by key: a lone key's name («⌘ derecho») is one key.
    var teclas: [String] {
        doble == true ? [deUnToque.nombre, deUnToque.nombre]
            : nombre.split(separator: " ", maxSplits: modificadoras.nonzeroBitCount).map(String.init)
    }
}
