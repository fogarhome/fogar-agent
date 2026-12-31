import FogarWire
import SwiftUI

/// The approvals, pending first (oldest first), then the closed ones as one line each. No box
/// per request: a hairline between them. A long tray scrolls in `alto`; the window and the menu
/// bar keep their room. `atajos`: ⌘⏎ approves the first normal-risk request and Denegar of the
/// first card takes the focus (only where the tray has a window of its own: the popover and the
/// menu bar, never next to the conversation's box).
struct ListaPermisos: View {
    let items: [WireApproval]
    var alto: CGFloat = 420
    var atajos = false
    @Environment(Bandeja.self) private var bandeja

    var body: some View {
        let _ = cuerpo("ListaPermisos")
        let lista = Bandeja.ordenar(items)
        let primeraNormal = atajos ? lista.first { bandeja.permite($0) == .contestar && $0.risk == .normal }?.id : nil
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(lista.enumerated()), id: \.element.id) { i, a in
                    let cerrada = a.resolved != nil
                    // A hairline between requests, and before the first closed one.
                    if i > 0, !cerrada || lista[i - 1].resolved == nil {
                        Rectangle().fill(Color.veta).frame(height: 1).padding(.vertical, cerrada ? 10 : 14)
                    }
                    TarjetaPermiso(permiso: a, enfocar: atajos && i == 0, atajo: a.id == primeraNormal)
                        .padding(.top, cerrada && i > 0 && lista[i - 1].resolved != nil ? 8 : 0)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        // As tall as the requests, up to `alto`; past it, it scrolls.
        .frame(maxHeight: alto)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Permisos")
    }
}

/// One request: what OpenClaw wants to do (plain text; a command in monospace, all of it
/// reachable, folded past a few lines), its risk, how long it waits, and Denegar / Aprobar.
/// Closed, one line that says how it ended, for the few seconds the agent keeps it.
struct TarjetaPermiso: View {
    let permiso: WireApproval
    var enfocar = false
    var atajo = false
    /// Said instead of the request's own title, without its glyph (in a chat, beside its door).
    var titulo: String?
    @Environment(Bandeja.self) private var bandeja
    @FocusState private var enDenegar: Bool
    @State private var abierto = false

    var body: some View {
        let _ = cuerpo("TarjetaPermiso")
        if let r = permiso.resolved { cerrada(r) } else { pendiente }
    }

    private var pendiente: some View {
        let a = permiso
        let permite = bandeja.permite(a)
        let ocupada = bandeja.ocupadas.contains(a.id)
        return HStack(alignment: .top, spacing: 10) {
            if titulo == nil { GlifoPermiso(kind: a.kind).frame(width: 14, height: 14).padding(.top, 3) }
            VStack(alignment: .leading, spacing: 8) {
                Text(titulo ?? a.title)
                    .font(Tipo.texto(15, peso: 600)).foregroundStyle(Color.hueso)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if !a.summary.isEmpty { Resumen(texto: a.summary, comando: a.kind == .exec, abierto: $abierto) }
                let fin = Bandeja.caduca(a.expires_at)
                if a.risk == .high || fin != nil {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        if a.risk == .high {
                            Text("Riesgo alto")
                                .font(Tipo.texto(13, peso: 550)).foregroundStyle(Color.hueso)
                        }
                        if let fin { CuentaAtras(fin: fin) }
                    }
                }
                if let aviso = bandeja.avisos[a.id] {
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        EstadoIcono(tono: .bad, tam: 12)
                        Text(aviso).foregroundStyle(Color.hueso)
                    }
                    .font(Tipo.meta)
                    .accessibilityElement(children: .combine)
                }
                botones(permite, ocupada: ocupada)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .onAppear { if enfocar { enDenegar = true } }
    }

    private func cerrada(_ r: WireApprovalResolution) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            // One text, so a long title and a long name share the room instead of one eating it.
            (Text(permiso.title).foregroundStyle(Color.huesoSuave)
                + Text("  \(Bandeja.cierre(r))").foregroundStyle(Color.huesoTenue))
                .lineLimit(2)
        }
        .font(Tipo.meta)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(permiso.title). \(Bandeja.cierre(r))")
    }

    @ViewBuilder
    private func botones(_ permite: Permite, ocupada: Bool) -> some View {
        // A long command is approved only after it was unfolded: every character on screen.
        let sinLeer = permiso.kind == .exec && Bandeja.plegable(permiso.summary) && !abierto
        HStack(spacing: 8) {
            Button { Task { await bandeja.contestar(permiso, aprobar: false) } } label: { Text("Denegar") }
                .buttonStyle(Pildora(pequena: true))
                .focused($enDenegar)
            switch permite {
            case .contestar:
                // High risk gets no emphasis and no shortcut: nothing approves it by habit.
                Button { Task { await bandeja.contestar(permiso, aprobar: true) } } label: { Text("Aprobar") }
                    .buttonStyle(Pildora(variante: permiso.risk == .normal ? .principal : .discreto, pequena: true, ocupado: ocupada))
                    .modifier(Atajo(activo: atajo))
                    .disabled(sinLeer)
                    .help(sinLeer ? "Despliega el comando entero para aprobarlo" : atajo ? "Aprobar (⌘⏎)" : "Aprobar")
                    .accessibilityHint(sinLeer ? "Despliega el comando entero para aprobarlo" : "")
            case .soloAdmin:
                Text("Solo un admin puede aprobarlo").meta()
            case .verEntero:
                Text(Bandeja.tieneOcultos(permiso.summary)
                     ? "Lleva caracteres ocultos: apruébalo en OpenClaw"
                     : "No se ve entero: apruébalo en OpenClaw").meta()
            case .cerrada:
                EmptyView()
            }
        }
        .disabled(ocupada)
    }

    private struct Atajo: ViewModifier {
        let activo: Bool
        func body(content: Content) -> some View {
            if activo { content.keyboardShortcut(.return, modifiers: .command) } else { content }
        }
    }
}

/// The summary as sent, all of it reachable (the core caps it at 2000 characters): a command in
/// monospace and selectable, so every character is read before approving. Past a few lines it
/// folds, with «Ver entero» to unfold it. Hidden characters show as ⟨U+202E⟩ in the warning colour.
struct Resumen: View {
    let texto: String
    let comando: Bool
    @Binding var abierto: Bool

    var body: some View {
        let _ = cuerpo("Resumen")
        let plegable = Bandeja.plegable(texto)
        let visible = Self.visible(texto)
        VStack(alignment: .leading, spacing: 6) {
            Text(visible)
                .font(comando ? .system(size: 12.5, design: .monospaced) : Tipo.texto(14))
                .foregroundStyle(comando ? Color.hueso : Color.huesoSuave)
                .lineLimit(plegable && !abierto ? 6 : nil)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, comando ? 10 : 0)
                .padding(.vertical, comando ? 8 : 0)
                .background {
                    if comando { RoundedRectangle(cornerRadius: Medida.radioChip).fill(Color.piedra) }
                }
                .accessibilityLabel(comando ? "Comando: \(String(visible.characters))" : String(visible.characters))
            if plegable {
                Button { abierto.toggle() } label: {
                    Text(abierto ? "Recoger" : "Ver entero · \(texto.count.formatted()) caracteres")
                }
                .buttonStyle(.plain)
                .font(Tipo.texto(13, peso: 550))
                .foregroundStyle(Color.huesoSuave)
            }
        }
    }

    /// The text with every hidden character spelled out (`Bandeja.esOculto`).
    static func visible(_ s: String) -> AttributedString {
        var out = AttributedString()
        var tramo = String.UnicodeScalarView()
        func volcar() {
            if !tramo.isEmpty { out += AttributedString(String(tramo)) }
            tramo = String.UnicodeScalarView()
        }
        for u in s.unicodeScalars {
            guard Bandeja.esOculto(u) else { tramo.append(u); continue }
            volcar()
            var marca = AttributedString(String(format: "⟨U+%04X⟩", u.value))
            marca.foregroundColor = .degradado
            out += marca
        }
        volcar()
        return out
    }
}

/// The kind of request, drawn in the brand's state-glyph stroke: a prompt for a command, two
/// linked nodes (the lienzo's thread) for a plugin action.
private struct GlifoPermiso: View {
    let kind: WireApprovalKind

    var body: some View {
        let _ = cuerpo("GlifoPermiso")
        Canvas { ctx, size in
            let s = size.width / 14
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * s, y: y * s) }
            let trazo = StrokeStyle(lineWidth: 1.6 * s, lineCap: .round, lineJoin: .round)
            var path = Path()
            switch kind {
            case .exec:
                path.move(to: p(2, 3)); path.addLine(to: p(6, 7)); path.addLine(to: p(2, 11))
                path.move(to: p(8, 11)); path.addLine(to: p(12.5, 11))
            default:
                path.addEllipse(in: CGRect(x: 1.2 * s, y: 8.2 * s, width: 4.6 * s, height: 4.6 * s))
                path.addEllipse(in: CGRect(x: 8.2 * s, y: 1.2 * s, width: 4.6 * s, height: 4.6 * s))
                path.move(to: p(5.2, 8.8)); path.addLine(to: p(8.8, 5.2))
            }
            ctx.stroke(path, with: .color(.huesoSuave), style: trazo)
        }
        .accessibilityHidden(true)
    }
}

/// «Caduca en 1:05», by the system clock; once a second only while on screen.
private struct CuentaAtras: View {
    let fin: Date

    var body: some View {
        let _ = cuerpo("CuentaAtras")
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            Text(Bandeja.cuentaAtras(fin, ahora: ctx.date)).meta().monospacedDigit()
        }
    }
}

/// The top band's «N permisos»: opens the tray in a popover (also ⌘⇧P).
struct PildoraPermisos: View {
    var compacta = false
    @Environment(Bandeja.self) private var bandeja

    var body: some View {
        let _ = cuerpo("PildoraPermisos")
        @Bindable var bandeja = bandeja
        let n = bandeja.pendientes.count
        let cuantos = n == 1 ? "1 permiso" : "\(n) permisos"
        Button { bandeja.mostrar.toggle() } label: {
            Label(compacta ? "\(n)" : cuantos, systemImage: "hand.raised.fill")
                .labelStyle(.titleAndIcon)
        }
        .accessibilityLabel(cuantos)
        .buttonStyle(Pildora(pequena: true))
        .help("Permisos pendientes (⌘⇧P)")
        .popover(isPresented: $bandeja.mostrar, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Fogar pide permiso").font(Tipo.h2).foregroundStyle(Color.hueso)
                    .accessibilityAddTraits(.isHeader)
                if bandeja.items.isEmpty {
                    Text("No queda nada por contestar.").meta()
                } else {
                    ListaPermisos(items: bandeja.items, alto: 520, atajos: true)
                }
            }
            .padding(16)
            .frame(width: 420)
            .background(Color.noche)
        }
    }
}
