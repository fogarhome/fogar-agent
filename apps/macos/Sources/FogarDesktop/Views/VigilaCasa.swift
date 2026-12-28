import FogarWire
import SwiftUI

/// The gateway's own state (`/system/state`) only while a page that shows it is in sight, for an
/// account that may see it, on the conversation connection (the one the agent pushes it to); a new
/// connection needs a new watch. The reads arrive in `conv.link.casa`.
struct VigilaCasa: ViewModifier {
    @Binding var rechazo: WireActionRefusal?
    @Environment(AgentLink.self) private var link
    @Environment(Conversacion.self) private var conv
    @Environment(\.ventanaVisible) private var visible
    /// One new watch after a `forbidden`, until a read gets through again (never a loop).
    @State private var reintentado = false
    /// The watch turn of the `.task` that is running; `nil` once it ended.
    @State private var turnoVista: Int?

    private struct Clave: Equatable {
        let puede: Bool
        let viva: Bool
        let visible: Bool
    }

    private var puede: Bool { link.puede("status") }

    func body(content: Content) -> some View {
        content
            .task(id: Clave(puede: puede, viva: conv.vivo, visible: visible)) { await vigilar() }
            .onChange(of: conv.link.casaError) { _, e in
                guard let e else { reintentado = false; return }
                // `forbidden`: the agent stopped the watch. Asked again once if the account still
                // may; a second `forbidden` stays on screen.
                guard e == .forbidden, puede, conv.vivo, !reintentado else { return }
                reintentado = true
                // Only while this page's watch is still the current one: after leaving (or a newer
                // watch) the retry would leave the watch on.
                guard let turno = turnoVista else { return }
                let enlace = conv.link
                Task {
                    guard turnoVista == turno else { return }
                    if case .actionRefused(let r) = await enlace.vigilarCasa(true, turno: turno) { rechazo = r.reason }
                }
            }
    }

    private func vigilar() async {
        rechazo = nil
        guard puede, conv.vivo, visible else { return }
        let enlace = conv.link
        let turno = enlace.nuevoTurnoCasa()
        turnoVista = turno
        if case .actionRefused(let r) = await enlace.vigilarCasa(true, turno: turno) { rechazo = r.reason }
        // Until the page goes away or the key changes (permission or connection lost).
        while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
        if turnoVista == turno { turnoVista = nil }
        // The stop goes out only if no newer watch took the turn meanwhile.
        Task { await enlace.vigilarCasa(false, turno: turno) }
    }
}
