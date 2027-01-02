import AppKit
import FogarWire
import SwiftUI

/// A document beside the chat, which goes on: its name, how to move through it, to save it and to
/// close it. By value: while it leaves the screen it is still what it was.
struct PanelVisor: View {
    let doc: Visor.Abierto
    @Environment(Conversacion.self) private var conv

    var body: some View {
        let _ = cuerpo("PanelVisor")
        let visor = conv.visor
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(doc.actual.nombre).font(Tipo.texto(14, peso: 600)).foregroundStyle(Color.hueso)
                        .lineLimit(1).truncationMode(.middle)
                        .accessibilityAddTraits(.isHeader)
                    Text(detalle).font(Tipo.texto(12)).foregroundStyle(Color.huesoTenue).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(doc.actual.nombre)
                PasaArchivos(abierto: doc, visor: visor)
                GuardarVisor(abierto: doc)
                Button { visor.quitar() } label: { Label("Cerrar el archivo", systemImage: "xmark") }
                    .buttonStyle(BotonIcono())
                    .help("Cerrar (Esc)")
            }
            .padding(.leading, 16).padding(.trailing, 12)
            .frame(height: RootView.cabecera)
            .background(ArrastraVentana())
            raya
            if doc.seVe {
                UtilesDocumento(mando: visor.mandoDocumento, nombre: doc.actual.nombre, cortado: doc.cortado)
                    .padding(.leading, 16).padding(.trailing, 12)
                    .frame(height: 40)
                raya
            }
            AvisoVisor()
            CuerpoVisor(abierto: doc, visor: visor)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.piedra)
                .overlay { FocoVisible(visor: visor, activo: visor.imagen == nil) }
            if doc.cortado {
                raya
                Text("Aquí se ve solo el principio. Guárdalo para tenerlo entero.")
                    .font(Tipo.texto(13)).suave()
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Color.columna)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Archivo abierto")
        .modifier(DiceVisor(abierto: doc))
    }

    private var raya: some View { Rectangle().fill(Color.velo).frame(height: 1) }
    private var detalle: String { Textos.datosArchivo(doc.actual) + doc.cual + (doc.cortado ? " · se ve solo el principio" : "") }
}

/// An image over the whole window, on the dark whatever the theme: what is around it does not
/// compete with it. What waits for the person stays in sight and can be pressed.
struct ImagenEncima: View {
    @Environment(Conversacion.self) private var conv
    @Environment(Navegacion.self) private var nav
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        let _ = cuerpo("ImagenEncima")
        let imagen = nav.seccion == .conversacion ? conv.visor.imagen : nil
        ZStack {
            if let imagen {
                Interior(abierto: imagen)
                    .environment(\.colorScheme, .dark)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: Medida.rapido), value: imagen == nil)
    }

    private struct Interior: View {
        let abierto: Visor.Abierto
        @Environment(Conversacion.self) private var conv

        var body: some View {
            let _ = cuerpo("ImagenEncima.Interior")
            let visor = conv.visor
            ZStack {
                Color(hex: 0x070B0C, alpha: 0.975)
                    .contentShape(Rectangle())
                    .onTapGesture { visor.quitar() }
                    .accessibilityHidden(true)
                CuerpoVisor(abierto: abierto, visor: visor)
                    .overlay { FocoVisible(visor: visor, activo: true) }
                    .padding(EdgeInsets(top: 56, leading: 64, bottom: 84, trailing: 64))
                HStack {
                    if abierto.archivos.count > 1 {
                        lado("Archivo anterior", "chevron.left", "(←)", abierto.hayAnterior) { visor.anterior() }
                        Spacer()
                        lado("Archivo siguiente", "chevron.right", "(→)", abierto.haySiguiente) { visor.siguiente() }
                    }
                }
                .padding(.horizontal, 10)
                VStack(spacing: 6) {
                    HStack(spacing: 6) {
                        Spacer()
                        PildorasVentana(compacta: true).environment(\.sobreImagen, true)
                        GuardarVisor(abierto: abierto)
                        Button { visor.quitar() } label: { Label("Cerrar la imagen", systemImage: "xmark") }
                            .buttonStyle(BotonIcono())
                            .help("Cerrar (Esc)")
                    }
                    .frame(height: 32)
                    AvisoVisor().fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(abierto.actual.nombre).font(Tipo.texto(14, peso: 600)).foregroundStyle(Color.hueso)
                            .lineLimit(1).truncationMode(.middle)
                            .help(abierto.actual.nombre)
                        Text(Textos.datosArchivo(abierto.actual) + abierto.cual)
                            .font(Tipo.texto(12.5)).foregroundStyle(Color.huesoTenue).fixedSize()
                    }
                    .padding(.horizontal, 50)
                    .accessibilityElement(children: .combine)
                    UtilesTamano(mando: visor.mandoImagen, ajuste: "Ver entera").frame(height: 30).opacity(abierto.seVe ? 1 : 0)
                        .disabled(!abierto.seVe)
                }
                .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 12)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Imagen abierta")
            .accessibilityAddTraits(.isModal)
            .modifier(DiceVisor(abierto: abierto))
        }

        private func lado(_ que: String, _ icono: String, _ tecla: String, _ hay: Bool, _ accion: @escaping () -> Void) -> some View {
            Button(action: accion) { Label(que, systemImage: icono).font(.system(size: 20, weight: .medium)) }
                .buttonStyle(BotonIcono(lado: 44))
                .disabled(!hay)
                .help("\(que) \(tecla)")
        }
    }
}

/// While an image covers the window, nothing under it takes the keyboard, a click or VoiceOver.
struct BajoLaImagen: ViewModifier {
    @Environment(Conversacion.self) private var conv
    @Environment(Navegacion.self) private var nav

    func body(content: Content) -> some View {
        let tapado = conv.visor.imagen != nil && nav.seccion == .conversacion
        content.disabled(tapado).accessibilityHidden(tapado)
    }
}

// MARK: Pieces of both

/// What is drawn, or why nothing is. Never an empty screen.
private struct CuerpoVisor: View {
    let abierto: Visor.Abierto
    let visor: Visor

    var body: some View {
        let _ = cuerpo("CuerpoVisor")
        let a = abierto.actual
        Group {
            switch abierto.estado {
            case .cerrado: Color.clear
            case .cargando(let tarda):
                EstadoArchivo(titulo: tarda ? "Está tardando más de lo normal" : "Abriendo…",
                              detalle: tarda ? "Puedes esperar, o cerrarlo y probar más tarde." : nil, espera: true, visor: visor)
            case .listo(.pdf(let d)): LienzoPDF(documento: d, nombre: a.nombre, visor: visor)
            case .listo(.texto(let t, _)):
                LienzoTexto(texto: t, fija: ["text/csv", "application/json"].contains(a.mime), nombre: a.nombre, visor: visor)
            case .listo(.tabla(let t, _)): LienzoTexto(texto: t, fija: true, tabla: true, nombre: a.nombre, visor: visor)
            case .listo(.imagen(let i, let entera)):
                LienzoImagen(imagen: i, entera: entera, nombre: a.nombre, visor: visor) { visor.quitar() }
            case .listo(.sinVista):
                EstadoArchivo(titulo: "Este tipo de archivo no se ve aquí", detalle: "Guárdalo y ábrelo con otra app.", accion: guardar, visor: visor)
            case .fallo(let f):
                EstadoArchivo(titulo: f.texto.titulo, detalle: f.texto.detalle, malo: f.malo,
                              accion: f.reintentable ? ("Reintentar", { visor.reintentar() }) : f.guardable ? guardar : nil, visor: visor)
            }
        }
        .id(a.id)
    }

    @Environment(Conversacion.self) private var conv
    private var guardar: (String, () -> Void) { ("Guardar…", { [a = abierto.actual] in conv.guardarAhora(a) }) }
}

private struct EstadoArchivo: View {
    let titulo: String
    let detalle: String?
    var malo = false
    var espera = false
    var accion: (titulo: String, hacer: () -> Void)?
    let visor: Visor
    @State private var visible = false

    var body: some View {
        let _ = cuerpo("EstadoArchivo")
        VStack(spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                if malo { EstadoIcono(tono: .bad, tam: 17) }
                Text(titulo).font(Tipo.h2).foregroundStyle(Color.hueso)
            }
            if let detalle { Text(detalle).font(Tipo.cuerpo).suave().lineSpacing(3) }
            if espera { LineaCargando().foregroundStyle(Color.hueso).padding(.top, 6) }
            if let accion {
                Button(accion.titulo, action: accion.hacer).buttonStyle(Pildora(pequena: true)).padding(.top, 8)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 400)
        .padding(28)
        // A quick one does not blink.
        .opacity(visible || !espera ? 1 : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(FocoVisor(visor: visor))
        .task {
            try? await Task.sleep(for: .milliseconds(200))
            if !Task.isCancelled { visible = true }
        }
    }
}

/// To the other files of the same message.
private struct PasaArchivos: View {
    let abierto: Visor.Abierto
    let visor: Visor

    var body: some View {
        let _ = cuerpo("PasaArchivos")
        if abierto.archivos.count > 1 {
            HStack(spacing: 0) {
                Button { visor.anterior() } label: { Label("Archivo anterior", systemImage: "chevron.left") }
                    .buttonStyle(BotonIcono()).disabled(!abierto.hayAnterior).help("Archivo anterior (←)")
                Button { visor.siguiente() } label: { Label("Archivo siguiente", systemImage: "chevron.right") }
                    .buttonStyle(BotonIcono()).disabled(!abierto.haySiguiente).help("Archivo siguiente (→)")
            }
            .fixedSize()
        }
    }
}

private struct GuardarVisor: View {
    let abierto: Visor.Abierto
    @Environment(Conversacion.self) private var conv

    var body: some View {
        let _ = cuerpo("GuardarVisor")
        let guarda = conv.visor.guardando == abierto.actual.id
        Button { conv.guardarAhora(abierto.actual) } label: {
            if guarda { Giro().frame(width: 13, height: 13) } else { Label("Guardar el archivo", systemImage: "arrow.down.to.line") }
        }
        .buttonStyle(BotonIcono())
        .disabled(!abierto.puedeGuardar || guarda)
        .help(guarda ? "Guardando…" : "Guardar… (⌘S)")
        .accessibilityLabel(guarda ? "Guardando" : "Guardar el archivo")
    }
}

/// Why the last «Guardar» did not work.
private struct AvisoVisor: View {
    @Environment(Conversacion.self) private var conv

    var body: some View {
        let _ = cuerpo("AvisoVisor")
        if let a = conv.visor.aviso {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                EstadoIcono(tono: .bad, tam: 12)
                Text(a).font(Tipo.texto(13, peso: 550)).foregroundStyle(Color.error)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
    }
}

/// The page, the size and the search of a document.
private struct UtilesDocumento: View {
    let mando: MandoArchivo
    let nombre: String
    let cortado: Bool
    @FocusState private var escribe: Bool

    var body: some View {
        let _ = cuerpo("UtilesDocumento")
        HStack(spacing: 2) {
            if let b = mando.busqueda {
                TextField("Buscar en el archivo", text: Binding(get: { mando.busqueda?.texto ?? "" }, set: { mando.buscar($0) }))
                    .textFieldStyle(.plain)
                    .font(Tipo.texto(14)).foregroundStyle(Color.hueso)
                    .padding(.horizontal, 9).frame(height: 28)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.noche))
                    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.bordeControl, lineWidth: 1) }
                    .focused($escribe)
                    .onKeyPress(.return, phases: .down) { t in mando.resultado(t.modifiers.contains(.shift) ? -1 : 1); return .handled }
                    .accessibilityLabel("Buscar en \(nombre)")
                Text(cuenta(b)).font(Tipo.texto(13)).monospacedDigit().suave().fixedSize().padding(.horizontal, 6)
                    .accessibilityAddTraits(.updatesFrequently)
                Button { mando.resultado(-1) } label: { Label("Resultado anterior", systemImage: "chevron.left") }
                    .buttonStyle(BotonIcono()).disabled(b.total == 0).help("Resultado anterior (⇧⌘G)")
                Button { mando.resultado(1) } label: { Label("Resultado siguiente", systemImage: "chevron.right") }
                    .buttonStyle(BotonIcono()).disabled(b.total == 0).help("Resultado siguiente (⌘G)")
                if mando.paginas > 0 {
                    Text("Pág. \(mando.pagina)").font(Tipo.texto(13)).monospacedDigit().suave().fixedSize().padding(.leading, 6)
                        .accessibilityLabel("Página \(mando.pagina) de \(mando.paginas)")
                }
                Button("Hecho") { mando.dejarDeBuscar(); mando.lienzo?.enfocar() }
                    .buttonStyle(Pildora(pequena: true)).help("Dejar de buscar (Esc)").padding(.leading, 4)
            } else {
                if mando.paginas > 0 {
                    Text("Página \(mando.pagina) de \(mando.paginas)").font(Tipo.texto(13)).monospacedDigit().suave().fixedSize()
                }
                Spacer(minLength: 8)
                UtilesTamano(mando: mando, ajuste: "Ajustar al ancho")
                Button { mando.empezarBusqueda() } label: { Label("Buscar en el archivo", systemImage: "magnifyingglass") }
                    .buttonStyle(BotonIcono()).help("Buscar en el archivo (⌘F)")
            }
        }
        .onChange(of: mando.pideBuscar) { Task { escribe = true } }
        .onChange(of: mando.busqueda == nil) { _, fin in if fin { mando.lienzo?.enfocar() } }
        .onChange(of: mando.busqueda.map(cuenta)) { _, c in
            if let c, !c.isEmpty { AccessibilityNotification.Announcement(c).post() }
        }
    }

    private func cuenta(_ b: MandoArchivo.Busqueda) -> String {
        if b.total > 0 { return "\(b.actual) de \(b.total)" }
        if b.sigue { return "Buscando…" }
        return b.texto.trimmingCharacters(in: .whitespacesAndNewlines).count < MandoArchivo.minimo ? "" : cortado ? "No aparece en esta parte" : "No aparece"
    }
}

private struct UtilesTamano: View {
    let mando: MandoArchivo
    let ajuste: String

    var body: some View {
        let _ = cuerpo("UtilesTamano")
        let tanto = "\(Int((mando.escala * 100).rounded())) %"
        HStack(spacing: 2) {
            if mando.estrecha {
                Button("Ampliar para leer") { mando.lienzo?.tamano(.ancho) }.buttonStyle(Pildora(pequena: true)).padding(.trailing, 6)
            }
            Button { mando.lienzo?.tamano(.menos) } label: { Label("Más pequeño", systemImage: "minus") }
                .buttonStyle(BotonIcono()).help("Más pequeño (⌘−)")
            Button { mando.lienzo?.tamano(.ajustado) } label: {
                Text(tanto).font(Tipo.texto(13)).monospacedDigit().frame(minWidth: 40)
            }
            .buttonStyle(AccionTexto(fondoEnReposo: false))
            .help("\(ajuste) (⌘0)")
            .accessibilityLabel("\(tanto). \(ajuste)")
            Button { mando.lienzo?.tamano(.mas) } label: { Label("Más grande", systemImage: "plus") }
                .buttonStyle(BotonIcono()).help("Más grande (⌘+)")
        }
        .fixedSize()
    }
}

/// The keyboard is in the file: seen only by who goes through the app with it.
private struct FocoVisible: View {
    let visor: Visor
    let activo: Bool

    var body: some View {
        let _ = cuerpo("FocoVisible")
        ZStack {
            Vigila(visor: visor)
            if activo && visor.conFoco && NSApp.isFullKeyboardAccessEnabled {
                Rectangle().strokeBorder(Color.hueso, lineWidth: 2).padding(2)
                    .background { Rectangle().strokeBorder(Color.noche, lineWidth: 2) }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private struct Vigila: NSViewRepresentable {
        let visor: Visor
        func makeNSView(context: Context) -> Vista { let v = Vista(); v.visor = visor; return v }
        func updateNSView(_ v: Vista, context: Context) {}

        final class Vista: NSView {
            var visor: Visor?
            private var mira: NSKeyValueObservation?
            override func hitTest(_ p: NSPoint) -> NSView? { nil }
            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                mira = window?.observe(\.firstResponder, options: [.initial]) { [weak self] w, _ in
                    MainActor.assumeIsolated {
                        let dentro = (w.firstResponder as? NSView)?.enElVisor == true
                        if let v = self?.visor, v.conFoco != dentro { v.conFoco = dentro }
                    }
                }
            }
        }
    }
}

/// Heard as well as seen: it opens, it is open, or why not.
private struct DiceVisor: ViewModifier {
    let abierto: Visor.Abierto

    func body(content: Content) -> some View {
        content
            .onChange(of: frase, initial: true) { _, f in if !f.isEmpty { AccessibilityNotification.Announcement(f).post() } }
    }

    private var frase: String {
        let n = abierto.actual.nombre
        switch abierto.estado {
        case .cerrado: return ""
        case .cargando(let tarda): return tarda ? "\(n) está tardando más de lo normal" : "Abriendo \(n)"
        case .listo(.sinVista): return "\(n) no se ve aquí. Puedes guardarlo."
        case .listo: return "\(n), abierto"
        case .fallo(let f): return "\(f.texto.titulo). \(f.texto.detalle)"
        }
    }
}
