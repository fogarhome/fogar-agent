import FogarWire
import Foundation

/// The chats put away (gateway 5.39). The agent's list never carries them: they are read when the
/// person looks at them. Archiving only takes a chat out of the list; writing in it brings it back.
@Observable final class Archivados {
    /// Of a chat in `GET /conversations`, what a row shows.
    nonisolated struct Chat: Decodable {
        let id: String
        let title: String?
        let last_turn_at: String?
        let owner_user_id: String?
        let group: String?

        var fila: WireSummary {
            WireSummary(id: id, title: title, private: owner_user_id != nil, last_turn_at: last_turn_at,
                        running: false, group: group, agent: nil, device: nil)
        }
    }

    /// This gateway can archive (`features` of `/auth/me`).
    private(set) var disponible = false
    /// nil: not read yet.
    private(set) var filas: [WireSummary]?
    /// Why they could not be read; what was on screen stays.
    private(set) var fallo: String?

    func mirar(_ p: Pasarela) async {
        guard let yo = try? await p.leer(Yo.self, .me), !Task.isCancelled else { return }
        disponible = yo.features?.contains("conversation_archive") == true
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
    func poner(_ id: String, archivado: Bool, _ p: Pasarela) async -> String? {
        do throws(FalloPasarela) {
            try await p.pedir(archivado ? .conversationArchive : .conversationUnarchive, id: id)
        } catch {
            return error.incierta ? "Fogar no ha contestado y no se sabe si se ha hecho. Mira cómo ha quedado la lista." : error.texto
        }
        if !archivado { filas?.removeAll { $0.id == id } }
        return nil
    }
}
