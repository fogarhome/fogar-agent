import FogarWire
import SwiftUI

/// The panel that rises from the box: the messages in the queue and the permission this chat waits
/// for, whose door the line opens beside it (`LineaChat`).
struct PanelCaja: View {
    /// Fogar is at work: the queue hangs from its flame.
    let trabaja: Bool
    @Environment(Conversacion.self) private var conv
    @Environment(Bandeja.self) private var bandeja

    var body: some View {
        let _ = cuerpo("PanelCaja")
        let permisos = bandeja.de(conversacion: conv.cabecera?.id).filter { $0.resolved == nil }
        let cola = conv.resumen.pendientes
        if !permisos.isEmpty || !cola.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                if !cola.isEmpty { Pendientes(lista: cola, trabaja: trabaja, alto: permisos.isEmpty ? 124 : 90) }
                if !permisos.isEmpty { PermisoEnChat(permisos: permisos) }
            }
            // On behind the box, past its round corners: its sides end in the line's, with no corner out.
            .background {
                Self.forma.fill(Color.noche.opacity(0.58))
                    .overlay { Self.forma.strokeBorder(Color.veloAlto, lineWidth: 1) }
                    .padding(.bottom, -TrazoChat.esquina)
            }
            .transition(.opacity)
        }
    }

    static let forma = UnevenRoundedRectangle(topLeadingRadius: Medida.radioBloque, topTrailingRadius: Medida.radioBloque)
}

/// The requests of this chat, one at a time beside the line's door, oldest first. The card is the
/// tray's own (`TarjetaPermiso`: what may be approved, and how, is decided there); no shortcuts
/// here (⌘⏎ never approves from the box).
private struct PermisoEnChat: View {
    let permisos: [WireApproval]
    /// The one on show; answered or gone, the next one takes its place.
    @State private var elegido: String?

    var body: some View {
        let _ = cuerpo("PermisoEnChat")
        let i = permisos.firstIndex { $0.id == elegido } ?? 0
        let a = permisos[i]
        VStack(alignment: .leading, spacing: 8) {
            if permisos.count > 1 {
                HStack(spacing: 10) {
                    Text("\(i + 1) de \(permisos.count)").meta().monospacedDigit()
                    Button("Ver el siguiente") { elegido = permisos[(i + 1) % permisos.count].id }
                        .buttonStyle(AccionTexto())
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            ScrollView {
                TarjetaPermiso(permiso: a, titulo: Self.titulo(a)).id(a.id)
            }
            .scrollBounceBehavior(.basedOnSize)
            // As tall as the request, up to 240 pt; past it, it scrolls.
            .frame(maxHeight: 240)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, 108 + 9 * CGFloat(min(permisos.count, TrazoChat.maxPuertas) - 1))
        .padding(.trailing, 18)
        .padding(.vertical, 14)
        // The door stands inside the panel.
        .frame(minHeight: TrazoChat.puerta.height + 16, alignment: .top)
        // Whole, or its buttons end under the box; it is bounded above, so the window still fits.
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Permisos")
    }

    /// A command is right below, whole: its title only says it is one.
    static func titulo(_ a: WireApproval) -> String {
        a.kind == .exec ? "Fogar pide permiso para ejecutar un comando" : "Fogar pide permiso: \(a.title)"
    }
}

/// The messages waiting for Fogar, fixed over the box like a chat's queue (the reply arriving in
/// the thread never pushes them out of sight): each with «Enviar ya» (mine) and «Quitar».
/// Delivered, a message leaves this list and takes its place in the thread.
private struct Pendientes: View {
    let lista: [WireMessage]
    let trabaja: Bool
    /// Of a long queue: less with a permission under it.
    let alto: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        let _ = cuerpo("Pendientes")
        VStack(alignment: .leading, spacing: 2) {
            Text(Textos.pendientesCabecera(lista.count)).meta()
                .padding(.leading, 38)
                .accessibilityAddTraits(.isHeader)
            // A long queue scrolls in a bounded strip: the box and the thread keep their room.
            if CGFloat(lista.count) * 34 > alto {
                ScrollView { filas }.frame(height: alto)
            } else {
                filas
            }
        }
        .padding(.top, 9)
        .padding(.bottom, 8)
        .background(alignment: .leading) {
            Rectangle().fill(trabaja ? Color.llama : Color.hueso).frame(width: 2.4).padding(.leading, 16.8)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Mensajes en cola")
    }

    private var filas: some View {
        VStack(spacing: 0) {
            ForEach(lista.enumerated().map { IdFila($0.offset, $0.element) }) { f in
                FilaPendiente(mensaje: f.mensaje, trabaja: trabaja)
            }
        }
        .animation(reduce ? nil : .easeOut(duration: Medida.base), value: lista.map(\.id))
    }

    /// A row keeps its identity while its text or state changes: the gateway's id, or its place
    /// when it has none.
    private struct IdFila: Identifiable {
        let id: String
        let mensaje: WireMessage
        init(_ i: Int, _ m: WireMessage) {
            id = m.id.isEmpty ? "#\(i)" : m.id
            mensaje = m
        }
    }
}

/// One pending message: one line of its text (all of it in the tooltip and for VoiceOver), who
/// sent it when it was another device, and its two ways out.
private struct FilaPendiente: View {
    let mensaje: WireMessage
    let trabaja: Bool
    @Environment(Conversacion.self) private var conv

    var body: some View {
        let _ = cuerpo("FilaPendiente")
        let quitando = conv.quitando.contains(mensaje.id)
        let enCamino = conv.reenvios[mensaje.id] != nil
        let conId = !mensaje.id.isEmpty
        let quitable = conId && conv.vivo && !quitando && !enCamino
        let enviable = conv.puedeEnviarYa(pendiente: mensaje)
        HStack(spacing: 8) {
            Circle().fill(Color.noche)
                .overlay { Circle().strokeBorder(trabaja ? Color.llama : Color.hueso, lineWidth: 2) }
                .frame(width: 12, height: 12)
                .padding(.leading, 12)
                .padding(.trailing, 6)
            if !mensaje.attachments.isEmpty {
                Image(systemName: "paperclip").font(.system(size: 12)).foregroundStyle(Color.huesoSuave)
            }
            Text(mensaje.enUnaLinea)
                .font(Tipo.texto(14))
                .foregroundStyle(Color.hueso)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(mensaje.enUnaLinea)
            if !mensaje.mine {
                Text(Textos.autorMensaje(mensaje)).meta().lineLimit(1).fixedSize()
            }
            Spacer(minLength: 8)
            if quitando || enCamino {
                Giro().frame(width: 11, height: 11).foregroundStyle(Color.huesoSuave)
            }
            if mensaje.mine && conId && mensaje.attachments.isEmpty {
                Button("Enviar ya") { conv.enviarYaAhora(pendiente: mensaje) }
                    .buttonStyle(AccionTexto())
                    .disabled(!enviable)
                    .help("Enviar ya: corta la respuesta y Fogar pasa a este mensaje")
            }
            if conId {
                BotonQuitar(etiqueta: "Quitar este mensaje antes de que Fogar lo lea") { conv.quitarAhora(mensaje.id) }
                    .disabled(!quitable)
            }
        }
        .padding(.trailing, 14)
        .frame(minHeight: 34)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(Textos.autorMensaje(mensaje)), en cola: \(mensaje.enUnaLinea)")
        // The buttons are inside the ignored children: VoiceOver gets them as actions.
        .accessibilityActions {
            if enviable {
                Button("Enviar ya") { conv.enviarYaAhora(pendiente: mensaje) }
            }
            if quitable {
                Button("Quitar") { conv.quitarAhora(mensaje.id) }
            }
        }
    }
}
