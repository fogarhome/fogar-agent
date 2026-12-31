import AppKit
import FogarWire
import SwiftUI

/// The files in the box, over what is being written: each as it will go, or why it cannot.
struct FichasAdjuntos: View {
    @Environment(Conversacion.self) private var conv

    var body: some View {
        let _ = cuerpo("FichasAdjuntos")
        let problemas = conv.problemas
        EnLineas(hueco: 8) {
            ForEach(conv.adjuntos) { a in FichaAdjunto(adjunto: a, problema: problemas[a.id], sube: conv.subiendo.contains(a.id)) { conv.quitarAdjunto(a.id) } }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Archivos del mensaje")
    }
}

private struct FichaAdjunto: View {
    let adjunto: Adjunto
    let problema: String?
    let sube: Bool
    let quitar: () -> Void

    var body: some View {
        let _ = cuerpo("FichaAdjunto")
        let forma = RoundedRectangle(cornerRadius: 10)
        let aviso = problema ?? adjunto.listo?.duda
        HStack(spacing: 9) {
            Group {
                if let m = adjunto.listo?.miniatura {
                    Image(decorative: m, scale: 2).resizable().scaledToFill()
                } else if case .preparando = adjunto.estado {
                    Giro().frame(width: 14, height: 14).foregroundStyle(Color.huesoSuave)
                } else {
                    Image(systemName: "doc.text").font(.system(size: 18)).foregroundStyle(Color.huesoSuave)
                }
            }
            .frame(width: 36, height: 36)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 0) {
                Text(Textos.medio(adjunto.nombre)).font(Tipo.texto(13)).foregroundStyle(Color.hueso)
                Text(aviso ?? adjunto.listo.map { Adjuntar.peso($0.datos.count) } ?? "Preparando…")
                    .font(Tipo.texto(12))
                    .foregroundStyle(problema == nil ? Color.huesoTenue : Color.error)
                    .lineLimit(3)
                    // A sentence goes in lines; a size is as wide as it is.
                    .frame(width: aviso == nil ? nil : 190, alignment: .leading)
            }
            .fixedSize()
            BotonQuitar(etiqueta: "Quitar \(adjunto.nombre)", accion: quitar).disabled(sube)
        }
        .padding(.leading, 8)
        .padding([.trailing, .vertical], 5)
        .background { forma.fill(Color.velo) }
        .overlay { if problema != nil { forma.strokeBorder(Color.error, lineWidth: 1.5) } }
        .help(adjunto.nombre)
        .accessibilityElement(children: .combine)
    }
}

/// A file of a message in the chat: an image is seen, anything else is its name; both can be saved.
struct AdjuntoVisto: View {
    let adjunto: WireAttachment
    let mensaje: WireMessage
    @Environment(AgentLink.self) private var link
    @Environment(Conversacion.self) private var conv
    @State private var imagen: CGImage?
    @State private var fallo = false

    var body: some View {
        let _ = cuerpo("AdjuntoVisto")
        let listo = conv.vivo && link.state.status?.phase == .ready
        contenido.task(id: listo) {
            guard adjunto.esImagen, imagen == nil, listo else { return }
            fallo = false
            // What will not come is a name to save; anything else is tried again, now and when
            // Fogar is back.
            for n in 0..<4 {
                do throws(FalloPasarela) {
                    imagen = try await conv.miniatura(adjunto, de: mensaje)
                    return
                } catch {
                    switch error {
                    case .ilegible, .demasiado, .noVale, .rechazado(400..<429, _): break
                    default:
                        if (try? await Task.sleep(for: Pasarela.espera(fallos: n))) != nil { continue }
                    }
                }
                break
            }
            if !Task.isCancelled { fallo = true }
        }
    }

    @ViewBuilder private var contenido: some View {
        if adjunto.esImagen && !fallo {
            let t = Self.hueco(adjunto)
            ZStack {
                Color.velo
                if let imagen { Image(decorative: imagen, scale: 2).resizable().scaledToFill() }
            }
            .frame(width: t.width, height: t.height)
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
            .help(adjunto.name)
            .contextMenu { Button("Guardar la imagen…") { conv.guardarAdjuntoAhora(adjunto, de: mensaje) } }
        } else {
            HStack(spacing: 8) {
                Image(systemName: adjunto.esImagen ? "photo" : "doc.text").foregroundStyle(Color.huesoSuave)
                Text(Textos.medio(adjunto.name)).foregroundStyle(Color.hueso)
                Button { conv.guardarAdjuntoAhora(adjunto, de: mensaje) } label: { Image(systemName: "arrow.down.to.line") }
                    .buttonStyle(AccionTexto(fondoEnReposo: false))
                    .help("Guardar…")
            }
            .font(Tipo.texto(13))
            .help(adjunto.name)
        }
    }

    /// Its place before it comes, so the thread does not jump: whole, up to 220×140.
    static func hueco(_ a: WireAttachment) -> CGSize {
        guard let w = a.width, let h = a.height, w > 0, h > 0 else { return CGSize(width: 220, height: 140) }
        let e = min(220 / CGFloat(w), 140 / CGFloat(h), 1)
        return CGSize(width: max(24, CGFloat(w) * e), height: max(24, CGFloat(h) * e))
    }
}

/// Where files are dropped, over the whole chat: AppKit asks the view on top, so the text field
/// never takes one and writes its path. Clicks go through.
/// shortcut: Photos drags a promise, not a file, and is not taken; receive it when somebody asks.
struct ZonaSuelta: NSViewRepresentable {
    let activa: Bool
    @Binding var sobre: Bool
    let soltar: ([OrigenAdjunto]) -> Void

    func makeNSView(context: Context) -> Vista { Vista() }

    func updateNSView(_ v: Vista, context: Context) {
        v.activa = activa
        v.sobre = { if sobre != $0 { sobre = $0 } }
        v.soltar = soltar
    }

    final class Vista: NSView {
        var activa = false
        var sobre: (Bool) -> Void = { _ in }
        var soltar: ([OrigenAdjunto]) -> Void = { _ in }

        init() {
            super.init(frame: .zero)
            registerForDraggedTypes([.fileURL, .png, .tiff])
        }

        @available(*, unavailable) required init?(coder: NSCoder) { nil }

        override func hitTest(_ p: NSPoint) -> NSView? { nil }

        override func draggingEntered(_ i: any NSDraggingInfo) -> NSDragOperation {
            guard activa else { return [] }
            sobre(true)
            return .copy
        }

        override func draggingExited(_ i: (any NSDraggingInfo)?) { sobre(false) }
        override func draggingEnded(_ i: any NSDraggingInfo) { sobre(false) }

        override func performDragOperation(_ i: any NSDraggingInfo) -> Bool {
            let o = OrigenAdjunto.de(i.draggingPasteboard)
            soltar(o)
            return !o.isEmpty
        }
    }
}

struct SueltaAqui: View {
    var body: some View {
        let forma = RoundedRectangle(cornerRadius: 14)
        Text("Suelta para adjuntar")
            .font(Tipo.texto(18, peso: 600))
            .foregroundStyle(Color.hueso)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background { forma.fill(Color.noche.opacity(0.94)) }
            .overlay { forma.strokeBorder(Color.hueso, style: StrokeStyle(lineWidth: 2.4, dash: [8, 6])) }
            .padding(10)
            .allowsHitTesting(false)
    }
}
