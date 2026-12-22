import FogarWire
import Foundation

// Conversation groups (IPC v15): OpenClaw's, shared by the whole home. The app keeps nothing:
// the catalogue and each conversation's group come from the agent, and every change is asked of
// it (one gateway call each); the list follows in the next push.

/// One section of the list: a group (`grupo`) or the conversations with none (`nil`).
struct SeccionGrupo: Identifiable, Equatable {
    let grupo: String?
    let conversaciones: [WireSummary]
    var id: String? { grupo }
}

extension Conversacion {
    /// The catalogue; `nil` = this gateway has no groups (or not known yet).
    var grupos: [String]? { link.grupos }

    /// Longest name the agent sends (`fogar_ports::ipc::GROUP_NAME_MAX_BYTES`), in UTF-8 bytes.
    static let grupoMaxBytes = 128

    /// The name the person typed, trimmed as the gateway trims it; `nil` when the agent would
    /// refuse it (blank, too long, control or invisible characters). The gateway has the last word.
    static func nombreGrupo(_ s: String) -> String? {
        let n = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let raro = n.unicodeScalars.contains {
            $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
                || $0.properties.generalCategory == .lineSeparator || $0.properties.generalCategory == .paragraphSeparator
        }
        return n.isEmpty || n.utf8.count > grupoMaxBytes || raro ? nil : n
    }

    /// The list by group: the catalogue's order (empty groups too, so a new one shows at once),
    /// then a group a conversation names that the catalogue does not have yet, then the ones with
    /// no group. Without groups (or with none at all) one section with no name: the list as before.
    static func secciones(_ lista: [WireSummary], catalogo: [String]?) -> [SeccionGrupo] {
        guard let catalogo else { return [SeccionGrupo(grupo: nil, conversaciones: lista)] }
        var orden = catalogo
        for c in lista {
            if let g = c.group, !orden.contains(g) { orden.append(g) }
        }
        var secciones = orden.map { g in SeccionGrupo(grupo: g, conversaciones: lista.filter { $0.group == g }) }
        let sueltas = lista.filter { $0.group == nil }
        if !sueltas.isEmpty || secciones.isEmpty {
            secciones.append(SeccionGrupo(grupo: nil, conversaciones: sueltas))
        }
        return secciones
    }

    /// A conversation can change group once it has a message: before that OpenClaw has no session
    /// for it (the gateway answers 502).
    static func movible(_ c: WireSummary) -> Bool { c.last_turn_at != nil }

    // MARK: Requests. Each returns the sentence to show when it was not done (`nil`: done).

    func crearGrupo(_ nombre: String) async -> String? {
        guard let n = Self.nombreGrupo(nombre) else { return Textos.grupo(.invalid) }
        return await pedirGrupo(.createGroup(WireGroupName(name: n)))
    }

    /// `grupo: nil` takes it out of any group.
    func moverAGrupo(_ id: String, grupo: String?) async -> String? {
        var g: String?
        if let grupo {
            guard let n = Self.nombreGrupo(grupo) else { return Textos.grupo(.invalid) }
            g = n
        }
        return await pedirGrupo(.moveToGroup(WireMoveToGroup(id: id, group: g)))
    }

    /// `nombre` exactly as the list gives it (it names the group).
    func renombrarGrupo(_ nombre: String, a nuevo: String) async -> String? {
        guard let n = Self.nombreGrupo(nuevo) else { return Textos.grupo(.invalid) }
        if n == nombre { return nil }
        return await pedirGrupo(.renameGroup(WireRenameGroup(name: nombre, to: n)))
    }

    func borrarGrupo(_ nombre: String) async -> String? {
        await pedirGrupo(.deleteGroup(WireGroupName(name: nombre)))
    }

    private func pedirGrupo(_ r: WireRequest) async -> String? {
        do {
            switch try await link.pedirAparte(r, plazo: .seconds(20)) {
            case .groupDone: return nil
            case .groupRefused(let x): return Textos.grupo(x.reason)
            case .refused(let x): return Textos.rechazo(x.reason)
            default: return Textos.grupo(.notReady)
            }
        } catch {
            return Textos.fallo(error)
        }
    }
}

extension Textos {
    /// Why a group change was not done.
    static func grupo(_ f: WireGroupFailure) -> String {
        switch f {
        case .invalid: "Ese nombre no sirve. Usa uno más corto, sin caracteres invisibles."
        case .notFound: "Ese grupo o esa conversación ya no está. La lista ya muestra cómo queda."
        case .exists: "Ya hay un grupo con ese nombre."
        case .tooMany: "Ya hay 100 grupos, el máximo. Borra alguno antes de crear otro."
        case .forbidden: "No tienes permiso para este cambio de grupo."
        case .unavailable: "OpenClaw no responde ahora mismo. Prueba otra vez en un momento."
        case .notReady: "No se ha podido hacer ahora. Prueba otra vez en un momento."
        }
    }

    static let grupoSinMensajes = "Escribe algo en esta conversación antes de moverla a un grupo."
    static let sinGrupo = "Sin grupo"

    static func borrarGrupoAviso(_ nombre: String) -> String {
        "Sus conversaciones se quedan, sin grupo. «\(nombre)» desaparece para toda la casa, también en OpenClaw."
    }
}
