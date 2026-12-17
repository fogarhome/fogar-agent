import FogarWire
import SwiftUI

/// The approvals, one card each, oldest first. A long tray scrolls in `alto`; the window and the
/// menu bar keep their room. `atajos`: ⌘⏎ approves the first normal-risk request and Denegar of
/// the first card takes the focus (only where the tray has a window of its own: the popover and
/// the menu bar, never next to the conversation's box).
struct ListaPermisos: View {
    let items: [WireApproval]
    var alto: CGFloat = 420
    var atajos = false
    @Environment(Bandeja.self) private var bandeja

    var body: some View {
        let primeraNormal = atajos ? items.first { bandeja.permite($0) == .contestar && $0.risk == .normal }?.id : nil
        ScrollView {
            LazyVStack(spacing: 10) {
                ForEach(Array(items.enumerated()), id: \.element.id) { i, a in
                    TarjetaPermiso(permiso: a, enfocar: atajos && i == 0, atajo: a.id == primeraNormal)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        // As tall as the cards, up to `alto`; past it, it scrolls.
        .frame(maxHeight: alto)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Permisos")
    }
}

/// One request: what OpenClaw wants to do (plain text; a command in monospace, all of it
/// reachable), its risk, how long it waits, and Denegar / Aprobar. Closed, it says how it ended
/// for the few seconds the agent keeps it.
struct TarjetaPermiso: View {
    let permiso: WireApproval
    var enfocar = false
    var atajo = false
    @Environment(Bandeja.self) private var bandeja
    @FocusState private var enDenegar: Bool

    var body: some View {
        let a = permiso
        let permite = bandeja.permite(a)
        let ocupada = bandeja.ocupadas.contains(a.id)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: a.kind == .exec ? "terminal" : "puzzlepiece.extension")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.huesoSuave)
                    .accessibilityHidden(true)
                Text(a.title)
                    .font(Tipo.texto(15, peso: 600)).foregroundStyle(Color.hueso)
                    .lineLimit(3)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                if a.risk == .high {
                    Estado(tono: .warn, texto: "Riesgo alto")
                        .font(Tipo.texto(12, peso: 550)).foregroundStyle(Color.hueso)
                        .fixedSize()
                }
            }
            if !a.summary.isEmpty { Resumen(texto: a.summary, comando: a.kind == .exec) }
            if let r = a.resolved {
                Estado(tono: r.decision == .approved ? .ok : .off, texto: Bandeja.cierre(r))
                    .font(Tipo.texto(13, peso: 550)).foregroundStyle(Color.hueso)
            } else {
                if let fin = Bandeja.caduca(a.expires_at) { CuentaAtras(fin: fin) }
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
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Medida.radioBloque).fill(Color.piedra))
        .overlay {
            RoundedRectangle(cornerRadius: Medida.radioBloque)
                .strokeBorder(a.risk == .high && a.resolved == nil ? Color.degradado.opacity(0.55) : Color.veta, lineWidth: 1)
        }
        .opacity(a.resolved == nil ? 1 : 0.8)
        .accessibilityElement(children: .contain)
        .onAppear { if enfocar { enDenegar = true } }
    }

    @ViewBuilder
    private func botones(_ permite: Permite, ocupada: Bool) -> some View {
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
                    .help(atajo ? "Aprobar (⌘⏎)" : "Aprobar")
            case .soloAdmin:
                Text("Solo un admin puede aprobarlo").meta()
            case .verEntero:
                Text("No se ve entero: apruébalo en OpenClaw").meta()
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

/// The summary as sent, all of it (the core caps it at 2000 characters; a long one makes the
/// list scroll): a command in monospace and selectable, so every character is read before
/// approving.
private struct Resumen: View {
    let texto: String
    let comando: Bool

    var body: some View {
        Text(texto)
            .font(comando ? .system(size: 12.5, design: .monospaced) : Tipo.texto(14))
            .foregroundStyle(comando ? Color.hueso : Color.huesoSuave)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(comando ? 10 : 0)
            .background {
                if comando { RoundedRectangle(cornerRadius: Medida.radioChip).fill(Color.noche) }
            }
            .accessibilityLabel(comando ? "Comando: \(texto)" : texto)
    }
}

/// «Caduca en 1:05», by the system clock; once a second only while on screen.
private struct CuentaAtras: View {
    let fin: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            Text(Bandeja.cuentaAtras(fin, ahora: ctx.date)).meta().monospacedDigit()
        }
    }
}

/// The toolbar's «N permisos»: opens the tray in a popover (also ⌘⇧P).
struct PildoraPermisos: View {
    @Environment(Bandeja.self) private var bandeja

    var body: some View {
        @Bindable var bandeja = bandeja
        let n = bandeja.pendientes.count
        Button { bandeja.mostrar.toggle() } label: {
            Label(n == 1 ? "1 permiso" : "\(n) permisos", systemImage: "hand.raised.fill")
                .labelStyle(.titleAndIcon)
        }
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
