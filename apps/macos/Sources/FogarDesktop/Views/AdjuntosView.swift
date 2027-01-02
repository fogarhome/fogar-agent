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

/// What Fogar left in a reply, under its text and in its order.
struct ArchivosRespuesta: View {
    let turno: WireTurn
    @Environment(Conversacion.self) private var conv

    var body: some View {
        let _ = cuerpo("ArchivosRespuesta")
        let archivos = conv.archivos(de: turno)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(archivos) { AdjuntoVisto(archivo: $0, entre: archivos) }
            if turno.files_left_out > 0 {
                Text(Textos.archivosFuera(turno.files_left_out)).font(Tipo.sub).suave()
                    .fixedSize(horizontal: false, vertical: true)
            }
            if conv.guardables(archivos).count > 1 { GuardarTodos(archivos: archivos) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Archivos de Fogar")
    }
}

/// Every file of a reply to a folder, and how it goes: there, where it was pressed.
private struct GuardarTodos: View {
    let archivos: [ArchivoHilo]
    @Environment(Conversacion.self) private var conv

    var body: some View {
        let _ = cuerpo("GuardarTodos")
        let t = conv.guardandoTodos
        let mia = t.map { t in archivos.contains { $0.id == t.de } } ?? false
        Button(mia ? "Guardando \(t?.va ?? 1) de \(t?.total ?? 1)…" : "Guardar todos…") { conv.guardarTodosAhora(archivos) }
            .buttonStyle(Pildora(pequena: true, ocupado: mia))
            .disabled(t != nil)
            .monospacedDigit()
    }
}

/// A file in the chat: an image is seen small, anything else is a row with its name; both open in
/// the viewer, with those `entre` which it is, and can be saved. The one open is marked. One of a
/// reply's that cannot be had is a row that says why, with nothing to press.
struct AdjuntoVisto: View {
    let archivo: ArchivoHilo
    let entre: [ArchivoHilo]
    @Environment(AgentLink.self) private var link
    @Environment(Conversacion.self) private var conv
    @State private var imagen: CGImage?
    @State private var fallo = false
    @State private var encima = false
    @Environment(SitioHilo.self) private var sitio: SitioHilo?

    var body: some View {
        let _ = cuerpo("AdjuntoVisto")
        let listo = conv.vivo && link.state.status?.phase == .ready
        contenido.onHover { encima = $0 }.background { if let sitio { SitioHilo.Ancla(sitio: sitio, id: archivo.id) } }.task(id: listo && archivo.fallo == nil) {
            guard archivo.esImagen, archivo.fallo == nil, imagen == nil, listo else { return }
            // A row and an image are not as tall: what is being read stays.
            if fallo { sitio?.sujetar(nil); fallo = false }
            // What will not come is a name to save; anything else is tried again, now and when
            // Fogar is back.
            for n in 0..<4 {
                do throws(FalloPasarela) {
                    imagen = try await conv.miniatura(archivo)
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
            if !Task.isCancelled { sitio?.sujetar(nil); fallo = true }
        }
    }

    @ViewBuilder private var contenido: some View {
        let datos = Textos.datosArchivo(nombre: archivo.nombre, mime: archivo.mime, bytes: archivo.bytes)
        if let f = archivo.fallo {
            HStack(alignment: .top, spacing: 10) {
                icono
                VStack(alignment: .leading, spacing: 0) {
                    nombre.lineLimit(1)
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if f.malo { EstadoIcono(tono: .bad, tam: 11) }
                        Text(f.enFila).font(Tipo.texto(12.5)).foregroundStyle(Color.huesoSuave)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, 8).padding(.trailing, 12).padding(.vertical, 6)
            .frame(maxWidth: ancho)
            .background { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.veta, lineWidth: 1) }
            .help(archivo.nombre)
            .accessibilityElement(children: .combine)
        } else if archivo.esImagen && !fallo {
            let t = Self.hueco(archivo), seMira = conv.visor.seMira(archivo.id)
            AbreArchivo(id: archivo.id, etiqueta: "Abrir \(archivo.nombre). \(datos)") { conv.ver(archivo, entre: entre) } dibujo: {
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
            .help(archivo.nombre)
            .contextMenu { Button("Guardar la imagen…") { conv.guardarAhora(archivo) } }
            .accessibilityAction(named: "Guardar") { conv.guardarAhora(archivo) }
        } else {
            let forma = RoundedRectangle(cornerRadius: 10), seMira = conv.visor.seMira(archivo.id)
            HStack(spacing: 0) {
                AbreArchivo(id: archivo.id, etiqueta: "\(archivo.cabe ? "Abrir" : "Ver por qué no se abre") \(archivo.nombre). \(datos)") { conv.ver(archivo, entre: entre) } dibujo: {
                    HStack(spacing: 10) {
                        icono
                        VStack(alignment: .leading, spacing: 0) {
                            nombre
                            Text(archivo.cabe ? datos : "\(datos) · no se puede abrir ni guardar").font(Tipo.texto(12.5)).foregroundStyle(Color.huesoSuave)
                        }
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, 8).padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                if archivo.cabe {
                    Button { conv.guardarAhora(archivo) } label: { Label("Guardar \(archivo.nombre)", systemImage: "arrow.down.to.line") }
                        .buttonStyle(BotonIcono())
                        .help("Guardar…")
                        .padding(.horizontal, 7)
                }
            }
            .frame(maxWidth: ancho)
            .background { forma.fill(encima || seMira ? Color.veloAlto : .velo) }
            .overlay { if seMira { forma.strokeBorder(Color.archivoAbierto, lineWidth: 1.5) } }
            .help(archivo.nombre)
        }
    }

    private var icono: some View {
        Image(systemName: archivo.esImagen ? "photo" : "doc.text").font(.system(size: 18)).foregroundStyle(Color.huesoSuave)
            .frame(width: 36, height: 36)
    }

    private var nombre: some View {
        Text(archivo.nombre).font(Tipo.texto(14)).foregroundStyle(Color.hueso).truncationMode(.middle)
    }

    /// A reply is as wide as the page; a bubble, less.
    private var ancho: CGFloat { archivo.deFogar ? 420 : 330 }

    /// Its place before it comes, so the thread does not jump: whole, up to 220×140; in a reply,
    /// 320×220.
    static func hueco(_ a: ArchivoHilo) -> CGSize {
        let (x, y): (CGFloat, CGFloat) = a.deFogar ? (320, 220) : (220, 140)
        guard let w = a.ancho, let h = a.alto, w > 0, h > 0 else { return CGSize(width: x, height: y) }
        let e = min(x / CGFloat(w), y / CGFloat(h), 1)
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
