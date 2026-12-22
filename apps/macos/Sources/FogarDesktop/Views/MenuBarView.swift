import AppKit
import FogarWire
import SwiftUI

/// The menu bar quick view: the state at a glance, the dictation from any app and a way into the
/// window. Never animates.
struct MenuBarView: View {
    @Environment(AgentLink.self) private var link
    @Environment(Conversacion.self) private var conversacion
    @Environment(DictadoSistema.self) private var dictado
    @Environment(Navegacion.self) private var nav
    @Environment(Bandeja.self) private var bandeja
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let t = Textos.titular(link.state, retirado: link.accesoRetirado)
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 8) {
                LineaViva(pose: .rest, etiqueta: "Fogar", quieta: true).frame(width: 58)
                Text("Desktop").meta()
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Fogar Desktop")

            VStack(alignment: .leading, spacing: 6) {
                Estado(tono: t.tono, texto: t.titulo)
                    .font(Tipo.texto(15, peso: 600)).foregroundStyle(Color.hueso)
                // All well needs one line; the account and the version are in Estado.
                if t.tono != .ok {
                    Text(t.sub).font(Tipo.texto(13)).suave()
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if !bandeja.items.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Fogar pide permiso").font(Tipo.texto(14, peso: 600)).foregroundStyle(Color.hueso)
                        .accessibilityAddTraits(.isHeader)
                    ListaPermisos(items: bandeja.items, alto: 360, atajos: true)
                }
            }

            if let modo = IconoModo(link.state, conversacion).texto {
                // Speaking or recording: say so, and offer the way to stop it right here.
                HStack(spacing: 10) {
                    Text(modo == "grabando" ? "Fogar te está escuchando" : "Fogar está hablando")
                        .font(Tipo.texto(14, peso: 550)).foregroundStyle(Color.hueso)
                    Spacer(minLength: 0)
                    if modo == "hablando" {
                        // The reply the person asked to hear: it plays to the end unless stopped here.
                        Button { conversacion.pararEscuchaAhora() } label: { Text("Parar") }
                            .buttonStyle(Pildora(pequena: true))
                            .accessibilityLabel("Parar la voz de la respuesta")
                    } else if conversacion.cancelable {
                        Button { conversacion.cancelarAhora() } label: { Text("Cancelar") }
                            .buttonStyle(Pildora(pequena: true))
                    } else if conversacion.grabando {
                        // Like the box: stop, and the text waits in the box. A dictation from any app
                        // ends as with its shortcut.
                        Button { if conversacion.enToma { conversacion.parar() } else { cerrar { dictado.aplicar(.termina) } } } label: { Text("Parar") }
                            .buttonStyle(Pildora(pequena: true))
                    }
                }
            }

            DictadoMenu(ocupado: ocupado, recientes: bandeja.items.isEmpty) { cerrar { if !ocupado { dictado.dictarManosLibres() } } }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Button { abrir(.conversacion) } label: { Text("Hablar con Fogar") }
                        .buttonStyle(Pildora(variante: .principal, pequena: true, ancho: true))
                    Button { abrir(.estado) } label: { Text("Estado") }
                        .buttonStyle(Pildora(pequena: true))
                }
                switch link.state {
                case .live(let s) where s.phase == .notPaired:
                    Button { abrir(.iniciarSesion) } label: { Text("Iniciar sesión…") }
                        .buttonStyle(Pildora(pequena: true, ancho: true))
                case .notRunning, .refused, .noLiveStatus, .unintelligible, .noVerificado:
                    Button { link.retryNow() } label: { Text("Volver a llamar al agente") }
                        .buttonStyle(Pildora(pequena: true, ancho: true))
                default:
                    EmptyView()
                }
            }

            Rectangle().fill(Color.veta).frame(height: 1)
            Button("Salir de Fogar Desktop") { NSApp.terminate(nil) }
                .buttonStyle(.plain)
                .font(Tipo.texto(13, peso: 550))
                .foregroundStyle(Color.huesoSuave)
                .keyboardShortcut("q")
        }
        .padding(18)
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

    /// Recording, or the last words still on their way: one take at a time.
    private var ocupado: Bool {
        switch dictado.fase {
        case .grabando, .transcribiendo: true
        default: conversacion.grabando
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

    private func abrir(_ s: Seccion) {
        nav.seccion = s
        openWindow(id: "main")
        NSApp.activate()
    }
}

/// Dictation from any app, at hand: on or off, its shortcuts, a take without them and the latest ones.
private struct DictadoMenu: View {
    @Environment(DictadoSistema.self) private var dictado
    /// Something is recording: that row has its own button.
    let ocupado: Bool
    /// Not under pending approvals: the panel would not fit a small screen.
    let recientes: Bool
    let dictar: () -> Void
    @Environment(\.openURL) private var openURL
    @State private var copiado: UUID?

    var body: some View {
        Grupo {
            FilaInterruptor(titulo: "Dictar en cualquier app",
                            encendido: Binding(get: { dictado.encendido }, set: { dictado.encender($0) }))
            if dictado.encendido {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(ModoDictado.allCases, id: \.self) { m in
                        if let a = dictado.atajos[m] {
                            HStack(spacing: 8) {
                                Text(m.titulo).font(Tipo.texto(13)).suave()
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Teclas(teclas: a.teclas).fixedSize()
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(m.titulo): \(a.nombre)")
                        }
                    }
                    if !dictado.confiada {
                        FraseFallo(texto: "Falta el permiso de Accesibilidad.")
                        Button("Dar permiso…") {
                            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility").map { openURL($0) }
                        }.buttonStyle(Pildora(pequena: true, ancho: true))
                    }
                    if !ocupado {
                        Button("Dictar con manos libres", action: dictar)
                            .buttonStyle(Pildora(pequena: true, ancho: true))
                            .padding(.top, 4)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 14)
            }
        }
        if recientes, !dictado.recientes.isEmpty {
            Grupo(titulo: "Últimos dictados", pie: "Púlsalos para copiarlos. Se borran al salir.") {
                ForEach(dictado.recientes) { d in
                    if d != dictado.recientes.first { Separador() }
                    FilaDicho(texto: d.texto, copiado: copiado == d.id) {
                        guard Pegado.copiar(d.texto, en: .general) else { return }
                        copiado = d.id
                        AccessibilityNotification.Announcement("Copiado").post()
                    }
                }
            }
            .task(id: copiado) {
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { copiado = nil }
            }
        }
    }
}

private struct FilaDicho: View {
    let texto: String
    let copiado: Bool
    let copiar: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: copiar) {
            HStack(spacing: 10) {
                Text(texto).font(Tipo.texto(13)).foregroundStyle(Color.hueso).lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: copiado ? "checkmark" : "doc.on.doc").font(.system(size: 11, weight: .medium))
                    .foregroundStyle(copiado ? Color.hueso : Color.huesoTenue).frame(width: 14)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 32)
            .background(hover ? Color.velo : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(texto)
        .accessibilityLabel(texto)
        .accessibilityHint("Copia el dictado")
    }
}

/// What the menu bar icon says: at rest, recording, speaking, or not connected.
enum IconoModo: Equatable {
    case reposo, desconectado, grabando, hablando

    init(_ state: AgentState, _ c: Conversacion) {
        // `hablando`: a reply the person asked to hear (notices' own voice is not wired yet).
        if c.grabando { self = .grabando }
        else if c.sonando { self = .hablando }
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

    var body: some View {
        let estado = modo.texto.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? titular
        let pide = permisos == 0 ? "" : permisos == 1 ? ". 1 permiso pendiente" : ". \(permisos) permisos pendientes"
        Image(nsImage: Self.icono(modo, aviso: permisos > 0))
            .accessibilityLabel("Fogar: \(estado)\(pide)")
            .help("Fogar: \(estado)\(pide)")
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
