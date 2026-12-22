import AppKit
import SwiftUI

/// «Voz» in Ajustes: dictation from any app, with a shortcut for each way to do it.
struct VozBloque: View {
    @Environment(DictadoSistema.self) private var dictado

    var body: some View {
        Bloque(titulo: "Voz") {
            Toggle("Dictar en cualquier app", isOn: Binding(get: { dictado.encendido }, set: { dictado.encender($0) }))
                .toggleStyle(.switch)
                .font(Tipo.cuerpo)
                .foregroundStyle(Color.hueso)
            Text("Fogar escribe lo que dices donde tengas el cursor y lo deja también en el portapapeles.")
                .meta().fixedSize(horizontal: false, vertical: true)
            if dictado.encendido { opciones }
        }
        // Leaving Ajustes while a shortcut is being read must not leave the others off.
        .onDisappear { dictado.dejarDeLeer() }
    }

    @ViewBuilder private var opciones: some View {
        Group {
            Text("Elige un atajo para cada forma, o deja vacía la que no uses.")
                .font(Tipo.cuerpo).foregroundStyle(Color.hueso)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(ModoDictado.allCases, id: \.self) { FilaAtajo(modo: $0) }
            if dictado.atajos[.hastaCallar] != nil {
                Picker("Silencio para terminar", selection: Binding(get: { dictado.silencio }, set: { dictado.esperarSilencio($0) })) {
                    ForEach(DictadoSistema.silencios, id: \.self) { ms in
                        Text("\((Double(ms) / 1000).formatted(.number.locale(Locale(identifier: "es")))) s").tag(ms)
                    }
                }
                .font(Tipo.cuerpo).foregroundStyle(Color.hueso)
                .fixedSize()
            }
            Text("Esc cancela el dictado. Ninguno dura más de 5 minutos.")
                .meta().fixedSize(horizontal: false, vertical: true)
            if !dictado.confiada {
                aviso(dictado.haySueltas
                        ? "Para pegar el texto y oír una tecla sola en otras apps, Fogar necesita el permiso de Accesibilidad."
                        : "Para pegar el texto, Fogar necesita el permiso de Accesibilidad. Sin él, solo lo copia.",
                      boton: "Abrir Accesibilidad",
                      url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
            }
            if dictado.fnOcupada {
                aviso("macOS también usa 🌐. En Teclado, pon «Pulsar 🌐 para» en «No hacer nada».",
                      boton: "Abrir Teclado",
                      url: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")
            }
        }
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
                .accessibilityLabel("\(leyendo ? "Pulsa el atajo…" : atajo?.nombre ?? "Elegir atajo"), \(modo.titulo)")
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
        return dictado.rechazados.contains(modo) ? "macOS no ha aceptado este atajo. Elige otro." : nil
    }
}
