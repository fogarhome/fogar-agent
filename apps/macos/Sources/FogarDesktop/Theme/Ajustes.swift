import SwiftUI

// The pieces of Ajustes: a group of rows on thin glass, each with its control on the right.

/// Rows that go together (HIG Boxes: grouped by their edge, never one box inside another). Between
/// two rows goes a `Separador`.
struct Grupo<Content: View>: View {
    var titulo: String?
    var pie: String?
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let titulo {
                Text(titulo).font(Tipo.texto(14, peso: 600)).foregroundStyle(Color.hueso)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.leading, 16)
            }
            VStack(spacing: 0) { content }
                .background(RoundedRectangle(cornerRadius: Medida.radioBloque).fill(Color.vidrioFino))
                .overlay(RoundedRectangle(cornerRadius: Medida.radioBloque).strokeBorder(Color.veta, lineWidth: 1))
            if let pie {
                Text(pie).meta().fixedSize(horizontal: false, vertical: true).padding(.horizontal, 16)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct Separador: View {
    var body: some View { Rectangle().fill(Color.veta).frame(height: 1).padding(.leading, 16) }
}

/// One setting: what it is, what it does, and its control. `fallo` goes under it, with its mark.
struct FilaAjuste<Control: View>: View {
    let titulo: String
    var detalle: String?
    var fallo: String?
    var fuerte = false
    @ViewBuilder let control: Control

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(titulo).font(Tipo.texto(15, peso: fuerte ? 600 : 450)).foregroundStyle(Color.hueso)
                    if let detalle { Text(detalle).meta() }
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                Spacer(minLength: 8)
                control
            }
            if let fallo { FraseFallo(texto: fallo) }
        }
        .modifier(EnFila())
    }
}

/// A row's margins, for the ones that are not a `Fila`.
struct EnFila: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(.horizontal, 16).padding(.vertical, 11)
            .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
    }
}

/// What failed, in words and with the broken arch.
struct FraseFallo: View {
    let texto: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            EstadoIcono(tono: .bad, tam: 12)
            Text(texto).font(Tipo.texto(13, peso: 550)).foregroundStyle(Color.error)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

struct FilaInterruptor: View {
    let titulo: String
    var detalle: String?
    var fallo: String?
    var fuerte = false
    @Binding var encendido: Bool

    var body: some View {
        FilaAjuste(titulo: titulo, detalle: detalle, fallo: fallo, fuerte: fuerte) {
            Toggle(titulo, isOn: $encendido).toggleStyle(Interruptor())
                // The style's representation does not carry its label over.
                .accessibilityLabel(titulo)
        }
    }
}

/// The switch in Fogar's ink. The system's one, tinted bone, looks almost the same on and off: here
/// fill, outline and the knob's side all change (HIG Toggles: not by colour alone).
struct Interruptor: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduce

    func makeBody(configuration: Configuration) -> some View {
        let on = configuration.isOn
        Button { configuration.isOn.toggle() } label: {
            Capsule().fill(on ? Color.accion : Color.velo)
                .strokeBorder(on ? Color.clear : Color.bordeControl, lineWidth: 1)
                .frame(width: 40, height: 24)
                .overlay(alignment: on ? .trailing : .leading) {
                    Circle().fill(on ? Color.sobreAccion : Color.huesoSuave).frame(width: 16, height: 16).padding(4)
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : Medida.apagado)
        .animation(reduce ? nil : .spring(duration: 0.25, bounce: 0), value: on)
        // VoiceOver finds a switch, not a button.
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch).labelsHidden()
        }
    }
}

/// The ✕ that takes something away. 24 pt to click (WCAG 2.5.8).
struct BotonQuitar: View {
    let etiqueta: String
    let accion: () -> Void

    var body: some View {
        Button(action: accion) { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)) }
            .buttonStyle(AccionTexto(fondoEnReposo: false))
            .help(etiqueta)
            .accessibilityLabel(etiqueta)
    }
}
