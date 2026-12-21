import AppKit
import SwiftUI

/// «Voz» in Ajustes: a shortcut for each way to dictate in any app.
struct VozBloque: View {
    @Environment(DictadoSistema.self) private var dictado

    var body: some View {
        Bloque(titulo: "Voz") {
            Text("Dicta en cualquier app. Elige un atajo para cada forma, o deja vacía la que no uses.")
                .font(Tipo.cuerpo).foregroundStyle(Color.hueso)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(ModoDictado.allCases, id: \.self) { FilaAtajo(modo: $0) }
            Text("Esc cancela el dictado. Ninguno dura más de 5 minutos.")
                .meta().fixedSize(horizontal: false, vertical: true)
            if dictado.faltaPermiso {
                aviso("Para oír una tecla sola en otras apps, Fogar necesita el permiso de Accesibilidad.",
                      boton: "Abrir Accesibilidad",
                      url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
            }
            if dictado.fnOcupada {
                aviso("macOS también usa 🌐. En Teclado, pon «Pulsar 🌐 para» en «No hacer nada».",
                      boton: "Abrir Teclado",
                      url: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")
            }
        }
        // Leaving Ajustes while a shortcut is being read must not leave the others off.
        .onDisappear { dictado.dejarDeLeer() }
    }

    private func aviso(_ texto: String, boton: String, url: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                EstadoIcono(tono: .warn, tam: 12)
                Text(texto).font(Tipo.cuerpo).foregroundStyle(Color.hueso)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Button(boton) { if let u = URL(string: url) { NSWorkspace.shared.open(u) } }
                .buttonStyle(Pildora(pequena: true))
        }
    }
}

private struct FilaAtajo: View {
    @Environment(DictadoSistema.self) private var dictado
    let modo: ModoDictado

    var body: some View {
        let atajo = dictado.atajos[modo]
        let leyendo = dictado.leyendo == modo
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(modo.titulo).font(Tipo.cuerpo).foregroundStyle(Color.hueso)
                    Text(modo.explicacion).meta().fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button(leyendo ? "Pulsa el atajo…" : atajo?.nombre ?? "Elegir atajo") {
                    if leyendo { dictado.dejarDeLeer() } else { dictado.leer(modo) }
                }
                .buttonStyle(Pildora(pequena: true))
                .accessibilityLabel("Atajo de «\(modo.titulo)»")
                .accessibilityValue(leyendo ? "Pulsa el atajo nuevo, o Esc para dejar el que había" : atajo?.nombre ?? "Sin atajo")
                Button { dictado.cambiar(modo, nil) } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Color.huesoSuave)
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Quitar el atajo")
                .accessibilityLabel("Quitar el atajo de «\(modo.titulo)»")
                // Its place stays, so the shortcuts keep their column.
                .opacity(atajo == nil || leyendo ? 0 : 1)
                .disabled(atajo == nil || leyendo)
                .accessibilityHidden(atajo == nil || leyendo)
            }
            if let texto = error(leyendo) {
                Text(texto).meta().foregroundStyle(Color.hueso).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func error(_ leyendo: Bool) -> String? {
        if leyendo { return dictado.problema }
        return dictado.ocupados.contains(modo) ? "Otra app ya usa este atajo. Elige otro." : nil
    }
}
