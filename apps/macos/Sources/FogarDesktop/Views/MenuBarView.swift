import AppKit
import FogarWire
import SwiftUI

/// The menu bar panel, read like a menu: rows of one shape, in a fixed order. The dictation's row
/// starts and ends a take in the same place. Never animates.
struct MenuBarView: View {
    @Environment(AgentLink.self) private var link
    @Environment(Conversacion.self) private var conversacion
    @Environment(DictadoSistema.self) private var dictado
    @Environment(Navegacion.self) private var nav
    @Environment(Bandeja.self) private var bandeja
    @Environment(Avisos.self) private var avisos
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let _ = cuerpo("MenuBarView")
        VStack(alignment: .leading, spacing: 0) {
            // First, whatever else there is: they wait for an answer.
            if !bandeja.items.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Fogar pide permiso").font(Tipo.texto(14, peso: 600)).foregroundStyle(Color.hueso)
                        .accessibilityAddTraits(.isHeader)
                    ListaPermisos(items: bandeja.items, alto: 360, atajos: true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                Raya()
            }
            if avisos.disponible {
                ListaAvisos(alto: bandeja.items.isEmpty ? 300 : 150)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                Raya()
            }
            estado
            Raya()
            filasDictado
            if conversacion.sonando {
                // The reply the person asked to hear: it plays to the end unless stopped here.
                FilaMenu("Parar la voz de la respuesta") { conversacion.pararEscuchaAhora() }
            }
            // Under pending approvals only the last one: the panel must fit a small screen.
            UltimosDictados(cuantos: bandeja.items.isEmpty ? 5 : 1)
            Raya()
            FilaMenu("Abrir Fogar") { abrir(.conversacion) }
            FilaMenu("Ajustes…", teclas: "⌘,") { abrir(.ajustes) }.keyboardShortcut(",")
            FilaMenu("Salir de Fogar Desktop", teclas: "⌘Q") { NSApp.terminate(nil) }.keyboardShortcut("q")
        }
        .padding(8)
        .frame(width: 340)
        .background {
            ZStack {
                Color.noche
                FondoVivo(calor: 0.3, humo: 0.8, quieto: true).padding(-40).offset(y: 60).opacity(0.9)
            }
        }
        .tint(.hueso)
        // The Accessibility grant may have arrived without this app coming to the front.
        .onAppear { dictado.arrancar() }
    }

    /// One quiet line when all is well; what is wrong, with its way out. It opens Conexión.
    @ViewBuilder private var estado: some View {
        let t = Textos.titular(link.state, retirado: link.accesoRetirado)
        Button { abrir(.ajustes, .conexion) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if t.tono == .bad { EstadoIcono(tono: .bad, tam: 12) }
                VStack(alignment: .leading, spacing: 4) {
                    Text(t.titulo).font(Tipo.texto(13, peso: t.tono == .ok ? 450 : 600))
                        .foregroundStyle(t.tono == .ok ? Color.huesoSuave : t.tono.colorTexto)
                    if t.tono != .ok { Text(t.sub).font(Tipo.texto(13)).suave() }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 5)
        }
        .buttonStyle(EstiloFilaMenu())
        .accessibilityHint("Abre Conexión")
        switch link.state {
        case .live(let s) where s.phase == .notPaired:
            FilaMenu("Iniciar sesión…") { abrir(.iniciarSesion) }
        case .notRunning, .refused, .noLiveStatus, .unintelligible, .noVerificado:
            FilaMenu("Volver a llamar al agente") { link.retryNow() }
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var filasDictado: some View {
        switch FilaDictado(dictado, conversacion) {
        case .apagado:
            FilaMenu("Activar el dictado…") {
                abrir(.ajustes, .dictado)
            }
        case .listo:
            FilaMenu("Dictar", teclas: dictado.atajos[.manosLibres]?.nombre) {
                cerrar { if FilaDictado(dictado, conversacion) == .listo { dictado.dictarManosLibres() } }
            }
        case .dictando:
            // Without Accessibility nothing can be pasted.
            FilaMenu(dictado.confiada ? "Terminar y pegar" : "Terminar y copiar") { cerrar { dictado.aplicar(.termina) } }
            descartar
        case .enChat:
            // Like the box: the text waits in it.
            FilaMenu("Terminar y dejarlo en el chat") { conversacion.parar() }
            FilaMenu("Descartar") { conversacion.descartar() }
        case .transcribiendo(let delSistema):
            FilaMenu("Transcribiendo…") {}.disabled(true)
            if delSistema { descartar }
        case .ocupado:
            FilaMenu("Micrófono en uso") {}.disabled(true)
        }
        if dictado.encendido, !dictado.confiada {
            FilaMenu("Dar permiso de Accesibilidad…", detalle: "Sin él, Fogar solo copia lo que dictas.") {
                URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility").map { openURL($0) }
            }
        }
    }

    private var descartar: some View {
        FilaMenu("Descartar", teclas: "Esc") {
            dictado.aplicar(.cancela)
            cerrar {}
        }
    }

    /// This panel has the keyboard: it closes first, so the words go to the app behind it (and a
    /// password field there is seen as one).
    private func cerrar(_ despues: @escaping () -> Void) {
        dismiss()
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            if let panel = NSApp.windows.first(where: { $0.isVisible && $0.className.contains("MenuBarExtra") }) {
                panel.close()
                try? await Task.sleep(for: .milliseconds(150))
            }
            despues()
        }
    }

    private func abrir(_ s: Seccion, _ a: ApartadoAjustes? = nil) {
        nav.ir(s, a)
        openWindow(id: "main")
        NSApp.activate()
    }
}

/// What the dictation's row offers: one take at a time, from any app or in the chat.
enum FilaDictado: Equatable {
    case apagado, listo, dictando, enChat
    /// `delSistema`: from any app, so it can still be thrown away.
    case transcribiendo(delSistema: Bool)
    /// The microphone is taken and nothing here can change it: a chat's take already on its way
    /// out, or one this app did not start.
    case ocupado

    init(_ d: DictadoSistema, _ c: Conversacion) {
        switch d.fase {
        case .grabando: self = .dictando
        case .transcribiendo: self = .transcribiendo(delSistema: true)
        case .reposo, .aviso:
            switch c.toma {
            case .abierta, .abriendo(fin: nil): self = .enChat
            case _ where c.transcribiendo: self = .transcribiendo(delSistema: false)
            case .cerrando, .abriendo: self = .ocupado
            case .ninguna where c.enToma: self = .enChat
            case .ninguna: self = c.grabando ? .ocupado : d.encendido ? .listo : .apagado
            }
        }
    }
}

/// A menu's row: the whole width answers to the pointer.
private struct EstiloFilaMenu: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @State private var hover = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(AccionTexto.fondo(hover: hover && isEnabled, pulsado: configuration.isPressed, activo: true, fondoEnReposo: false)))
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : Medida.apagado)
            .onHover { hover = $0 }
    }
}

private struct FilaMenu: View {
    let titulo: String
    var teclas: String?
    var detalle: String?
    let accion: () -> Void

    init(_ titulo: String, teclas: String? = nil, detalle: String? = nil, accion: @escaping () -> Void) {
        self.titulo = titulo
        self.teclas = teclas
        self.detalle = detalle
        self.accion = accion
    }

    var body: some View {
        let _ = cuerpo("FilaMenu")
        Button(action: accion) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(titulo).font(Tipo.texto(14)).foregroundStyle(Color.hueso)
                    if let detalle { Text(detalle).meta() }
                }
                .padding(.vertical, detalle == nil ? 0 : 5)
                Spacer(minLength: 0)
                if let teclas {
                    HStack(spacing: 5) {
                        // In the row's ink, not the coloured emoji.
                        if teclas.hasPrefix("🌐") { Image(systemName: "globe").accessibilityHidden(true) }
                        Text(teclas.replacing("🌐 ", with: ""))
                    }
                    .font(Tipo.texto(13)).foregroundStyle(Color.huesoTenue).fixedSize()
                }
            }
        }
        .buttonStyle(EstiloFilaMenu())
    }
}

private struct Raya: View {
    var body: some View {
        let _ = cuerpo("Raya")
        Rectangle().fill(Color.veta).frame(height: 1).padding(.horizontal, 10).padding(.vertical, 6)
    }
}

/// The latest dictations: a click copies one, and the panel stays to say so.
private struct UltimosDictados: View {
    let cuantos: Int
    @Environment(DictadoSistema.self) private var dictado
    @State private var copiado: UUID?

    var body: some View {
        let _ = cuerpo("UltimosDictados")
        if !dictado.recientes.isEmpty {
            Raya()
            VStack(alignment: .leading, spacing: 0) {
                Text(cuantos == 1 ? "Último dictado" : "Últimos dictados").font(Tipo.texto(12, peso: 550)).foregroundStyle(Color.huesoTenue)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 24)
                    .help("Se borran al salir de Fogar Desktop")
                    .accessibilityAddTraits(.isHeader)
                ForEach(dictado.recientes.prefix(cuantos)) { d in
                    Button {
                        guard Pegado.copiar(d.texto, en: .general) else { return }
                        copiado = d.id
                        AccessibilityNotification.Announcement("Copiado").post()
                    } label: {
                        HStack(spacing: 10) {
                            Text(d.texto).font(Tipo.texto(14)).foregroundStyle(Color.hueso).lineLimit(1)
                            Spacer(minLength: 0)
                            Image(systemName: copiado == d.id ? "checkmark" : "square.on.square").font(.system(size: 11, weight: .medium))
                                .foregroundStyle(copiado == d.id ? Color.hueso : Color.huesoTenue).frame(width: 14)
                        }
                    }
                    .buttonStyle(EstiloFilaMenu())
                    .help(d.texto)
                    .accessibilityLabel(d.texto)
                    .accessibilityHint("Copia el dictado")
                }
            }
            .task(id: copiado) {
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { copiado = nil }
            }
        }
    }
}

/// What the menu bar icon says: at rest, recording, speaking, or not connected.
enum IconoModo: Equatable {
    case reposo, desconectado, grabando, hablando

    init(_ state: AgentState, _ c: Conversacion, _ a: Avisos) {
        // `hablando`: a reply the person asked to hear, or an alert.
        if c.grabando { self = .grabando }
        else if c.sonando || a.alertas.contains(where: a.hablando) { self = .hablando }
        else { self = state.status?.phase == .ready ? .reposo : .desconectado }
    }

    var texto: String? {
        switch self {
        case .grabando: "grabando"
        case .hablando: "hablando"
        case .reposo, .desconectado: nil
        }
    }
}

/// The menu bar icon: the F of the brand as a template image (follows the menu bar's own colour),
/// with a small dot when Fogar is not connected, a solid ring while recording and two sound arcs
/// while speaking. VoiceOver reads the state.
struct MenuBarIcono: View {
    let modo: IconoModo
    let titular: String
    /// Pending approvals: a filled badge on the F (the count is in the label and the tooltip).
    var permisos = 0
    /// Alerts nobody has seen: the same badge.
    var avisos = 0

    var body: some View {
        let _ = cuerpo("MenuBarIcono")
        let estado = modo.texto.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? titular
        let pide = permisos == 0 ? "" : permisos == 1 ? ". 1 permiso pendiente" : ". \(permisos) permisos pendientes"
        let avisa = avisos == 0 ? "" : avisos == 1 ? ". 1 aviso pendiente" : ". \(avisos) avisos pendientes"
        Image(nsImage: Self.icono(modo, aviso: permisos > 0 || avisos > 0))
            .accessibilityLabel("Fogar: \(estado)\(pide)\(avisa)")
            .help("Fogar: \(estado)\(pide)\(avisa)")
    }

    private struct Clave: Hashable { let modo: IconoModo; let aviso: Bool }
    private static var cache: [Clave: NSImage] = [:]

    static func icono(_ modo: IconoModo, aviso: Bool = false) -> NSImage {
        let clave = Clave(modo: modo, aviso: aviso)
        if let img = cache[clave] { return img }
        let geo = LineaGeometry.shared
        let end = geo.idx["bar"]?.1 ?? 0
        let pts = Array(geo.word[0...end])
        let xs = pts.map(\.x), ys = pts.map(\.y)
        let minX = xs.min() ?? 0, maxX = xs.max() ?? 1, minY = ys.min() ?? 0, maxY = ys.max() ?? 1
        // Wider while recording or speaking: the mark sits beside the F, not on it.
        let ancho: CGFloat = modo == .grabando || modo == .hablando ? 26 : 18
        let size = NSSize(width: ancho, height: 18)
        let img = NSImage(size: size, flipped: true) { rect in
            let caja = NSRect(x: 0, y: 0, width: 18, height: rect.height)
            let k = min((caja.width - 3) / (maxX - minX), (caja.height - 3) / (maxY - minY))
            let ox = (caja.width - (maxX - minX) * k) / 2, oy = (caja.height - (maxY - minY) * k) / 2
            let path = NSBezierPath()
            for (i, p) in pts.enumerated() {
                let q = NSPoint(x: ox + (p.x - minX) * k, y: oy + (p.y - minY) * k)
                if i == 0 { path.move(to: q) } else { path.line(to: q) }
            }
            path.lineWidth = 1.6
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            NSColor.black.setStroke()
            NSColor.black.setFill()
            path.stroke()
            // A template image: the badge takes the menu bar's own colour, like the rest (no amber).
            if aviso {
                NSColor.clear.setFill()
                let halo = NSBezierPath(ovalIn: NSRect(x: 11, y: 0, width: 7.5, height: 7.5))
                NSGraphicsContext.current?.compositingOperation = .clear
                halo.fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                NSColor.black.setFill()
                NSBezierPath(ovalIn: NSRect(x: 12, y: 1, width: 5.5, height: 5.5)).fill()
            }
            switch modo {
            case .reposo:
                break
            case .desconectado:
                NSBezierPath(ovalIn: NSRect(x: rect.width - 6, y: rect.height - 6, width: 5, height: 5)).fill()
            case .grabando:
                NSBezierPath(ovalIn: NSRect(x: 17, y: 5, width: 8, height: 8)).fill()
            case .hablando:
                for (r, x) in [(3.5, 18.0), (6.5, 18.0)] {
                    let arco = NSBezierPath()
                    arco.appendArc(withCenter: NSPoint(x: x, y: 9), radius: r, startAngle: -50, endAngle: 50)
                    arco.lineWidth = 1.5
                    arco.lineCapStyle = .round
                    arco.stroke()
                }
            }
            return true
        }
        img.isTemplate = true
        cache[clave] = img
        return img
    }
}
