import AppKit
import SwiftUI

/// Dictado: dictation from any app and a shortcut for each way to do it.
struct AjustesDictado: View {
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
                                dictado.haySueltas ? "Sin él, Fogar solo copia el texto y no oye una tecla sola, como fn."
                                    : "Sin él, Fogar solo copia el texto: no puede pegarlo.",
                                boton: "Dar permiso…", variante: .principal,
                                url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                    }
                    if dictado.fnOcupada {
                        permiso("macOS también usa la tecla fn", "En Teclado, pon la tecla del globo en «No hacer nada».",
                                boton: "Abrir Teclado…", variante: .discreto,
                                url: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")
                    }
                }
            }
            if dictado.encendido {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Atajos").font(Tipo.texto(14, peso: 600)).foregroundStyle(Color.hueso).padding(.leading, 16)
                        .accessibilityAddTraits(.isHeader)
                    Renglon {
                        ForEach(ModoDictado.allCases, id: \.self) { m in
                            if m != ModoDictado.allCases.first { EntreCeldas() }
                            CeldaAtajo(modo: m)
                        }
                    }
                    Text("Una tecla sola, como fn, también vale con dos toques: púlsala dos veces al elegir el atajo. Esc cancela el dictado. Ninguno dura más de 5 minutos.")
                        .meta().fixedSize(horizontal: false, vertical: true).padding(.horizontal, 16)
                }
                if dictado.atajos[.hastaCallar] != nil {
                    Grupo(titulo: "Al terminar") {
                        FilaAjuste(titulo: "Silencio para terminar", detalle: "Solo en «Hasta que te calles».") {
                            Desplegable(etiqueta: "Silencio para terminar",
                                        valor: Binding(get: { dictado.silencio }, set: { dictado.esperarSilencio($0) }),
                                        opciones: DictadoSistema.silencios.map { ($0, "\((Double($0) / 1000).formatted(.number.locale(Locale(identifier: "es")))) s") })
                        }
                    }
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
}

/// A way to dictate and its shortcut: the keys stand on the line the three share, and are the
/// button that changes it.
private struct CeldaAtajo: View {
    @Environment(DictadoSistema.self) private var dictado
    let modo: ModoDictado

    var body: some View {
        let atajo = dictado.atajos[modo]
        let leyendo = dictado.leyendo == modo
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .bottom) {
                // One button in its three states, so changing the shortcut does not lose the focus.
                Button { if leyendo { dictado.dejarDeLeer() } else { dictado.leer(modo) } } label: {
                    if leyendo {
                        Text("Pulsa las teclas").font(Tipo.texto(15, peso: 550)).foregroundStyle(Color.hueso).frame(height: 50)
                    } else if let atajo { Teclas(teclas: atajo.teclas) } else {
                        UnevenRoundedRectangle(topLeadingRadius: 10, topTrailingRadius: 10)
                            .stroke(Color.huesoTenue, style: StrokeStyle(lineWidth: 1.6, dash: [4, 4]))
                            .frame(width: 52, height: 49)
                            .contentShape(Rectangle())
                    }
                }
                .buttonStyle(BotonTeclas())
                .help(leyendo ? "Cancelar" : atajo == nil ? "Añadir atajo" : "Cambiar el atajo")
                .accessibilityLabel(leyendo ? "Pulsa las teclas para «\(modo.titulo)»"
                                    : atajo.map { "\($0.nombre), atajo de «\(modo.titulo)»" } ?? "Añadir atajo a «\(modo.titulo)»")
                .accessibilityHint(leyendo ? "Cancela" : atajo == nil ? "" : "Cambia el atajo")
                // The keyboard is being read right now: the flame's line, as while recording.
                Rectangle().fill(leyendo ? Color.llama : .hueso).frame(height: 2).offset(y: 1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 96, alignment: .bottom)
            .overlay(alignment: .topTrailing) {
                if !leyendo, atajo != nil {
                    BotonQuitar(etiqueta: "Quitar el atajo de «\(modo.titulo)»") { dictado.cambiar(modo, nil) }.padding(6)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(modo.titulo).font(Tipo.texto(15, peso: 600)).foregroundStyle(Color.hueso)
                Text(modo.explicacion).meta()
                if let f = leyendo ? dictado.problema : dictado.rechazados.contains(modo) ? "macOS no ha aceptado este atajo. Elige otro." : nil {
                    FraseFallo(texto: f)
                }
                if leyendo {
                    Button("Cancelar") { dictado.dejarDeLeer() }.buttonStyle(Pildora(pequena: true)).padding(.top, 4)
                } else if atajo == nil {
                    Button("Añadir atajo") { dictado.leer(modo) }.buttonStyle(Pildora(pequena: true)).padding(.top, 4)
                        .accessibilityHidden(true) // the empty key above is the same button
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14).padding(.top, 11).padding(.bottom, 14)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(modo.titulo)
    }
}

private struct BotonTeclas: ButtonStyle {
    @State private var hover = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .brightness(configuration.isPressed ? -0.06 : hover ? 0.06 : 0)
            .contentShape(Rectangle())
            .onHover { hover = $0 }
    }
}

/// A shortcut drawn as its keys, smaller when they do not fit.
private struct Teclas: View {
    let teclas: [String]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            fila(ancho: 50, alto: 50, texto: 16, margen: 14)
            fila(ancho: 32, alto: 40, texto: 13, margen: 8)
            fila(ancho: 26, alto: 34, texto: 11, margen: 5)
        }
    }

    private func fila(ancho: CGFloat, alto: CGFloat, texto: CGFloat, margen: CGFloat) -> some View {
        let forma = RoundedRectangle(cornerRadius: alto / 5)
        return HStack(spacing: 5) {
            ForEach(Array(teclas.enumerated()), id: \.offset) { _, t in
                HStack(spacing: 6) {
                    if t.hasPrefix("🌐") {
                        Image(systemName: "globe").font(.system(size: texto - 1))
                        Text("fn")
                    } else {
                        Text(t)
                    }
                }
                .font(Tipo.texto(texto, peso: 600)).foregroundStyle(Color.hueso).lineLimit(1).fixedSize()
                .padding(.horizontal, margen)
                .frame(minWidth: ancho, minHeight: alto)
                .background(forma.fill(LinearGradient(colors: [.teclaAlta, .teclaBaja], startPoint: .top, endPoint: .bottom)))
                .overlay(forma.strokeBorder(Color.bordeControl, lineWidth: 1))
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
