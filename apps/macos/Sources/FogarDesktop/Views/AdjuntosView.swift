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
    @Environment(Conversacion.self) private var conv
    @State private var encima = false

    var body: some View {
        let _ = cuerpo("FichaAdjunto")
        let forma = RoundedRectangle(cornerRadius: 10)
        let id = adjunto.id.uuidString
        HStack(spacing: 9) {
            // What is ready can be looked at before it goes; the rest was never read.
            if adjunto.listo != nil {
                AbreArchivo(id: id, etiqueta: "Abrir \(adjunto.nombre)", valor: valor) { conv.ver(adjunto) } dibujo: { cara }
            } else {
                cara.accessibilityElement(children: .combine)
            }
            BotonQuitar(etiqueta: "Quitar \(adjunto.nombre)", accion: quitar).disabled(sube)
        }
        .padding(.leading, 8)
        .padding([.trailing, .vertical], 5)
        .background { forma.fill(encima && adjunto.listo != nil ? Color.veloAlto : .velo) }
        .overlay {
            if problema != nil { forma.strokeBorder(Color.error, lineWidth: 1.5) }
            else if conv.visor.seMira(id) { forma.strokeBorder(Color.archivoAbierto, lineWidth: 1.5) }
        }
        .onHover { encima = $0 }
        .help(adjunto.nombre)
        .accessibilityElement(children: .contain)
    }

    /// What is written under its name, and its size too: the label would hide them from VoiceOver.
    private var valor: String {
        [problema ?? adjunto.listo?.duda, adjunto.listo.map { Adjuntar.peso($0.datos.count) }].compactMap { $0 }.joined(separator: ". ")
    }

    private var cara: some View {
        let aviso = problema ?? adjunto.listo?.duda
        return HStack(spacing: 9) {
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
        }
        .contentShape(Rectangle())
    }
}

/// What opens a file in the viewer, with a click, Return or Space. Closed, the keyboard and
/// VoiceOver come back to it.
struct AbreArchivo<Dibujo: View>: View {
    let id: String
    let etiqueta: String
    var valor = ""
    let abrir: () -> Void
    @ViewBuilder let dibujo: Dibujo
    @Environment(Conversacion.self) private var conv
    @FocusState private var enfocado: Bool
    @AccessibilityFocusState private var leido: Bool

    var body: some View {
        let _ = cuerpo("AbreArchivo")
        Button(action: abrir) { dibujo }
            .buttonStyle(.plain)
            .focused($enfocado)
            .onKeyPress(.return) { abrir(); return .handled }
            .accessibilityLabel(etiqueta)
            .accessibilityValue(valor)
            .accessibilityAddTraits(conv.visor.seMira(id) ? .isSelected : [])
            .accessibilityFocused($leido)
            .onChange(of: conv.visor.vuelta) { _, v in
                // Later: what covered it is still going.
                if v?.id == id { Task { (enfocado, leido) = (true, true) } }
            }
    }
}

/// A file of a message in the chat: an image is seen small, anything else is a row with its name;
/// both open in the viewer and can be saved. The one open is marked.
struct AdjuntoVisto: View {
    let adjunto: WireAttachment
    let mensaje: WireMessage
    @Environment(AgentLink.self) private var link
    @Environment(Conversacion.self) private var conv
    @State private var imagen: CGImage?
    @State private var fallo = false
    @State private var encima = false
    @Environment(SitioHilo.self) private var sitio: SitioHilo?

    var body: some View {
        let _ = cuerpo("AdjuntoVisto")
        let listo = conv.vivo && link.state.status?.phase == .ready
        contenido.onHover { encima = $0 }.background { if let sitio { SitioHilo.Ancla(sitio: sitio, id: conv.clave(adjunto, de: mensaje)) } }.task(id: listo) {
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
        let id = conv.clave(adjunto, de: mensaje)
        let seMira = conv.visor.seMira(id)
        let datos = Textos.datosArchivo(nombre: adjunto.name, mime: adjunto.mime, bytes: Int(adjunto.size))
        let cabe = adjunto.size <= ArchivoVisible.maxBytes
        if adjunto.esImagen && !fallo {
            let t = Self.hueco(adjunto)
            AbreArchivo(id: id, etiqueta: "Abrir \(adjunto.name). \(datos)") { conv.ver(adjunto, de: mensaje) } dibujo: {
                ZStack {
                    Color.velo
                    if let imagen { Image(decorative: imagen, scale: 2).resizable().scaledToFill() }
                    if encima { Color.velo }
                }
                .frame(width: t.width, height: t.height)
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .contentShape(Rectangle())
            }
            .overlay { if seMira { RoundedRectangle(cornerRadius: 12).strokeBorder(Color.archivoAbierto, lineWidth: 2).padding(-4) } }
            .help(adjunto.name)
            .contextMenu { Button("Guardar la imagen…") { conv.guardarAdjuntoAhora(adjunto, de: mensaje) } }
            .accessibilityAction(named: "Guardar") { conv.guardarAdjuntoAhora(adjunto, de: mensaje) }
        } else {
            let forma = RoundedRectangle(cornerRadius: 10)
            HStack(spacing: 0) {
                AbreArchivo(id: id, etiqueta: "\(cabe ? "Abrir" : "Ver por qué no se abre") \(adjunto.name). \(datos)") { conv.ver(adjunto, de: mensaje) } dibujo: {
                    HStack(spacing: 10) {
                        Image(systemName: adjunto.esImagen ? "photo" : "doc.text").font(.system(size: 18)).foregroundStyle(Color.huesoSuave)
                            .frame(width: 36, height: 36)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(adjunto.name).font(Tipo.texto(14)).foregroundStyle(Color.hueso).truncationMode(.middle)
                            Text(cabe ? datos : "\(datos) · no se puede abrir ni guardar").font(Tipo.texto(12.5)).foregroundStyle(Color.huesoSuave)
                        }
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, 8).padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                if cabe {
                    Button { conv.guardarAdjuntoAhora(adjunto, de: mensaje) } label: { Label("Guardar \(adjunto.name)", systemImage: "arrow.down.to.line") }
                        .buttonStyle(BotonIcono())
                        .help("Guardar…")
                        .padding(.horizontal, 7)
                }
            }
            .frame(maxWidth: 330)
            .background { forma.fill(encima || seMira ? Color.veloAlto : .velo) }
            .overlay { if seMira { forma.strokeBorder(Color.archivoAbierto, lineWidth: 1.5) } }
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
