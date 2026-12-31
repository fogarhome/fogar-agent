import FogarWire
import Foundation

nonisolated struct AvisoEliminar: Equatable {
    let titulo: String
    let texto: String
}

/// The chats put away (gateway 5.39), and deleting any of them (5.41). The agent's list never
/// carries the archived ones: they are read when the person looks at them. Archiving only takes a
/// chat out of the list; writing in it brings it back.
@Observable final class Archivados {
    /// Of a chat in `GET /conversations`, what a row shows.
    nonisolated struct Chat: Decodable {
        let id: String
        let title: String?
        let last_turn_at: String?
        let owner_user_id: String?
        let group: String?
        let deleting: Bool?

        var fila: WireSummary {
            WireSummary(id: id, title: title, private: owner_user_id != nil, last_turn_at: last_turn_at,
                        running: false, group: group, agent: nil, device: nil, deleting: deleting == true)
        }
    }

    /// This gateway can archive (`features` of `/auth/me`).
    private(set) var disponible = false
    /// And delete for good.
    private(set) var elimina = false
    /// And take files in a message, up to this (gateway 5.42); nil, it cannot.
    private(set) var adjuntos: LimitesAdjuntos?
    /// Asked here, with no answer yet.
    private(set) var eliminando: Set<String> = []
    /// What became of each one that is not surely gone, until it is told: it may come a minute later.
    var avisos: [AvisoEliminar] = []
    /// One at a time: each may hold for a minute one of the two calls the app has for all it shows.
    /// shortcut: the ones waiting are forgotten if the app quits; the chats are still there then.
    private var ultima: Task<Void, Never>?
    /// The account that asked is gone: what waits is not asked in the name of the next one.
    private var cerrado = false
    /// nil: not read yet.
    private(set) var filas: [WireSummary]?
    /// Why they could not be read; what was on screen stays.
    private(set) var fallo: String?

    func mirar(_ p: Pasarela) async {
        var fallos = 0
        while !Task.isCancelled {
            do throws(FalloPasarela) {
                let yo = try await p.leer(Yo.self, .me)
                guard !Task.isCancelled else { return }
                disponible = yo.features?.contains("conversation_archive") == true
                elimina = yo.features?.contains("conversation_delete") == true
                adjuntos = yo.features?.contains("attachments") == true ? yo.attachment_limits : nil
                return
            } catch {
                if [.ilegible, .demasiado, .noVale].contains(error) { return }
            }
            try? await Task.sleep(for: Pasarela.espera(fallos: fallos))
            fallos += 1
        }
    }

    /// While one of them is being deleted: nobody tells when it is gone.
    func seguir(_ p: Pasarela) async {
        var vueltas = 0
        repeat {
            await cargar(p)
            try? await Task.sleep(for: Pasarela.espera(fallos: vueltas))
            vueltas += 1
        } while !Task.isCancelled && filas?.contains(where: \.deleting) == true
    }

    func cargar(_ p: Pasarela) async {
        do throws(FalloPasarela) {
            let leidas = try await p.leer([Chat].self, .archivedConversations).map(\.fila)
            guard !Task.isCancelled else { return }
            (filas, fallo) = (leidas, nil)
        } catch {
            guard !Task.isCancelled else { return }
            fallo = error.texto
        }
    }

    /// The reason it failed; nil, done. The list itself follows from the gateway's event.
    /// shortcut: one brought back that is not among the 50 the agent lists is seen in neither;
    /// when homes keep more, the list needs pages.
    func poner(_ c: WireSummary, archivado: Bool, _ p: Pasarela) async -> String? {
        do throws(FalloPasarela) {
            try await p.pedir(archivado ? .conversationArchive : .conversationUnarchive, id: c.id)
        } catch {
            return error.quizaHecho ? "Fogar no ha contestado y no se sabe si se ha hecho. Mira cómo ha quedado la lista." : error.texto
        }
        filas?.removeAll { $0.id == c.id }
        // Open, it still has a title.
        if archivado { filas = [c] + (filas ?? []) }
        return nil
    }

    /// For good, here and in OpenClaw. The gateway takes minutes sometimes and goes on when nobody
    /// waits; the agent hears when it is gone.
    func eliminar(_ id: String, nombre: String, _ p: Pasarela) async {
        guard eliminando.insert(id).inserted else { return }
        let antes = ultima
        let esta = Task {
            await antes?.value
            guard !cerrado else { return }
            if let f = await borrar(id, p) {
                avisos.append(AvisoEliminar(titulo: Textos.tituloEliminar(f, nombre), texto: Textos.falloEliminar(f)))
            }
            eliminando.remove(id)
        }
        ultima = esta
        await esta.value
    }

    func cerrar() { cerrado = true }

    private func borrar(_ id: String, _ p: Pasarela) async -> FalloPasarela? {
        do throws(FalloPasarela) {
            try await p.pedir(.conversationDelete, id: id)
        } catch {
            if case .rechazado(404, _) = error {} else { return error }
        }
        filas?.removeAll { $0.id == id }
        return nil
    }
}
