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
            RoundedRectangle(cornerRadius: 12, style: .circular).fill(on ? Color.accion : Color.velo)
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

/// What a pill that opens something says: the value and its chevron.
struct EtiquetaDesplegable: View {
    let texto: String
    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: texto).lineLimit(1).truncationMode(.middle).frame(maxWidth: 230, alignment: .leading).fixedSize(horizontal: texto.count < 28, vertical: false)
            Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
        }
    }
}

extension View {
    /// What a page says before its first group: aligned with the groups' text, and close to the first.
    func entrada() -> some View { meta().fixedSize(horizontal: false, vertical: true).padding(.horizontal, 16).padding(.bottom, -14) }

    /// The page's unsaved changes, always in sight at its foot.
    /// `fallo`: why the last save did not go, where the eye is and not up the page.
    /// `descartar` `nil`: what waits is only a proposal, with nothing to go back to.
    /// `aviso`: what saving will change, said before it is pressed.
    /// `boton`: what saving is called when it makes something new; it is then «Cancelar» that leaves it.
    func barraGuardar(_ hay: Bool, boton: String = "Guardar", puede: Bool = true, guardando: Bool = false, fallo: String? = nil,
                      aviso: String? = nil, margen: CGFloat = 28,
                      guardar: @escaping () -> Void, descartar: (() -> Void)?) -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) {
            if hay {
                VStack(alignment: .leading, spacing: 8) {
                    if let fallo { FraseFallo(texto: fallo).padding(.top, 4) }
                    if let aviso {
                        Text(aviso).font(Tipo.texto(14)).foregroundStyle(Color.hueso).fixedSize(horizontal: false, vertical: true).padding(.top, 4)
                    }
                    HStack(spacing: 8) {
                        Text(boton != "Guardar" || aviso != nil && !guardando ? "" : guardando ? "Guardando…" : descartar == nil ? "Sin guardar todavía" : "Cambios sin guardar").font(Tipo.texto(14)).foregroundStyle(Color.huesoSuave)
                        Spacer(minLength: 12)
                        if let descartar { Button(boton == "Guardar" ? "Descartar" : "Cancelar", action: descartar).buttonStyle(Pildora(pequena: true)).disabled(guardando) }
                        Button(boton, action: guardar)
                            .buttonStyle(Pildora(variante: .principal, pequena: true, ocupado: guardando))
                            .keyboardShortcut("s", modifiers: .command)
                            .disabled(!puede || guardando)
                    }
                }
                .padding(.leading, 16).padding(.trailing, 10).padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: Medida.radioBloque).fill(Color.piedra))
                .overlay(RoundedRectangle(cornerRadius: Medida.radioBloque).strokeBorder(Color.veta, lineWidth: 1))
                .frame(maxWidth: 760)
                .padding(.horizontal, margen).padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                // What scrolls under it fades out instead of showing around it.
                .background(LinearGradient(colors: [.noche.opacity(0), .noche], startPoint: .top, endPoint: .center))
                .onChange(of: fallo) { _, f in if let f { AccessibilityNotification.Announcement(f).post() } }
            }
        }
    }
}
