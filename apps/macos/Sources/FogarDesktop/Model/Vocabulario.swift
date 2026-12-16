import FogarWire
import Foundation
import Observation

/// The person's speech vocabulary (IPC v10): the «Aprendido · Deshacer» notice over the box and the
/// «Mi vocabulario» list in Ajustes. The gateway keeps the words and rules (and learns them from
/// how the person corrects a dictation); this only asks for them when they are shown. Memory only:
/// nothing is written to disk and no text is logged.
///
/// Every request goes on a connection of its own, one at a time (`ConversationLink.pedirAparte`):
/// each waits on a gateway call in the agent, and the agent answers a second read while one runs
/// with `busy`.
@Observable
final class Vocabulario {
    /// What the list shows: nothing asked yet, the lists on their way, or why there are none.
    enum Estado: Equatable {
        case sinPedir
        case cargando
        case listo
        case error(String)
    }

    /// What is wrong with a text before it is sent.
    nonisolated enum TextoNoValido: Error, Equatable, Sendable {
        case vacio
        case largo
    }

    /// The notice on screen: what the gateway learned, and the sentence that says it.
    struct Aprendido: Equatable {
        let seq: Int
        let entradas: [WireVocabularyEntry]
        let texto: String
    }

    /// `fogar_ports::ipc::VOCABULARY_TERM_MAX_BYTES` and `VOCABULARY_RULE_MAX_BYTES`.
    static let palabraMaxBytes = 40
    static let reglaMaxBytes = 60
    /// A gateway call (the agent's `http_timeout` plus queueing, ~15 s): a little longer here.
    static let plazo = Duration.seconds(20)
    /// How long «Deshecho» stays before the notice goes.
    static let plazoDeshecho = Duration.seconds(3)

    let link: ConversationLink

    // MARK: The list

    private(set) var estado: Estado = .sinPedir
    private(set) var palabras: [WireVocabularyEntry] = []
    private(set) var reglas: [WireVocabularyEntry] = []
    /// One sentence about the last add or delete that did not go through (cleared by the next one).
    private(set) var aviso: String?
    /// An add is on its way (one at a time), and the rows whose delete is.
    private(set) var anadiendo = false
    private(set) var borrando: Set<WireVocabularyEntry> = []

    // MARK: The notice

    /// The last notice the person is done with (undone, or its «Deshecho» shown): `seq` is shown
    /// once. shortcut: compared by equality, so an agent restart that numbers a new notice with
    /// this same `seq` stays hidden once; at most one notice, until the next event.
    private(set) var descartada: Int?
    /// «Deshacer» is on its way, what went wrong with it (and for which notice), and the notice it undid.
    private(set) var deshaciendo = false
    private(set) var errorDeshacer: (seq: Int, texto: String)?
    private(set) var deshechaSeq: Int?

    init(link: ConversationLink) {
        self.link = link
    }

    /// The agent's conversation connection is up (and with it, a link to ask the gateway through).
    var vivo: Bool { link.enlace == .viva }

    // MARK: Pure rules

    /// Trimmed, and 1...`max` bytes (the gateway counts bytes, not letters).
    static func limpiar(_ s: String, max: Int) -> Result<String, TextoNoValido> {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return .failure(.vacio) }
        return t.utf8.count > max ? .failure(.largo) : .success(t)
    }

    /// The notice for what the view says was learned: `nil` when there is nothing readable to show
    /// or that `seq` was already dealt with.
    static func noticia(_ l: WireLearned?, descartada: Int?) -> Aprendido? {
        guard let l, l.seq != descartada, let texto = Textos.aprendido(l.entries) else { return nil }
        return Aprendido(seq: l.seq, entradas: l.entries, texto: texto)
    }

    /// The agent's `learned`, while connected (a stale view cannot be undone).
    var aprendido: Aprendido? {
        guard vivo else { return nil }
        return Self.noticia(link.vista?.learned, descartada: descartada)
    }

    /// Changes with every learned event (Ajustes reads the list again).
    var seqAprendido: Int? { link.vista?.learned?.seq }

    /// The notice is done with: it does not come back.
    func cerrar(_ seq: Int) { descartada = seq }

    // MARK: Requests

    /// What an answer was, in the words the person reads.
    private enum Resultado {
        case ok(WireResponse)
        case no(String)
    }

    private func pedir(_ r: WireRequest) async -> Resultado {
        do {
            switch try await link.pedirAparte(r, plazo: Self.plazo) {
            case .vocabularyRefused(let x): return .no(Textos.vocabulario(x.reason))
            case .refused(let x): return .no(Textos.rechazo(x.reason))
            case let respuesta: return .ok(respuesta)
            }
        } catch {
            return .no(Textos.fallo(error))
        }
    }

    /// Reads both lists again (what was shown is dropped first: it may be another account's).
    func cargar() async {
        guard estado != .cargando else { return }
        estado = .cargando
        palabras = []
        reglas = []
        aviso = nil
        for kind in [WireVocabularyKind.term, .rule] {
            switch await pedir(.listVocabulary(WireListVocabulary(kind: kind))) {
            case .ok(.vocabularyList(let l)) where l.kind == kind:
                let filas = l.entries.filter { $0.kind == kind && Textos.entrada($0) != nil }
                if kind == .term { palabras = filas } else { reglas = filas }
            case .ok:
                estado = .error(Textos.fallo(CommandError.unexpected))
                return
            case .no(let texto):
                estado = .error(texto)
                return
            }
        }
        estado = .listo
    }

    /// `nil`: added. Otherwise the sentence to show next to the field.
    func anadirPalabra(_ texto: String) async -> String? {
        switch Self.limpiar(texto, max: Self.palabraMaxBytes) {
        case .failure(let e): return Textos.textoNoValido(e)
        case .success(let t): return await anadir(.addVocabularyTerm(WireAddTerm(term: t)))
        }
    }

    /// `nil`: added. Otherwise the sentence to show next to the fields.
    func anadirRegla(oido: String, escrito: String) async -> String? {
        switch (Self.limpiar(oido, max: Self.reglaMaxBytes), Self.limpiar(escrito, max: Self.reglaMaxBytes)) {
        case (.failure(let e), _), (_, .failure(let e)): return Textos.textoNoValido(e)
        case (.success(let de), .success(let a)): return await anadir(.addVocabularyRule(WireAddRule(from: de, to: a)))
        }
    }

    private func anadir(_ r: WireRequest) async -> String? {
        guard !anadiendo else { return Textos.vocabulario(.busy) }
        anadiendo = true
        aviso = nil
        defer { anadiendo = false }
        switch await pedir(r) {
        case .ok(.vocabularyAdded(let e)):
            // Added twice, or already there: the gateway answers the row it has.
            guard Textos.entrada(e) != nil else { return Textos.fallo(CommandError.unexpected) }
            if e.kind == .term, !palabras.contains(where: { $0.id == e.id }) { palabras.insert(e, at: 0) }
            if e.kind == .rule, !reglas.contains(where: { $0.id == e.id }) { reglas.insert(e, at: 0) }
            return nil
        case .ok: return Textos.fallo(CommandError.unexpected)
        case .no(let texto): return texto
        }
    }

    /// The row's delete: `nil` when it is done (or was already gone), else why not.
    private func borrarFila(_ e: WireVocabularyEntry) async -> String? {
        switch await pedir(.deleteVocabulary(WireDeleteVocabulary(kind: e.kind, id: e.id))) {
        case .ok(.vocabularyDeleted): return nil
        case .ok: return Textos.fallo(CommandError.unexpected)
        case .no(let texto): return texto
        }
    }

    /// «Borrar» on a row of the list.
    func borrar(_ e: WireVocabularyEntry) async {
        guard !borrando.contains(e) else { return }
        borrando.insert(e)
        aviso = nil
        defer { borrando.remove(e) }
        if let texto = await borrarFila(e) {
            aviso = texto
            return
        }
        palabras.removeAll { $0 == e }
        reglas.removeAll { $0 == e }
    }

    /// «Deshacer» on the notice: every entry in it is deleted (a row already gone is quiet, so
    /// trying again after a refusal repeats nothing that matters). Stops at the first refusal; the
    /// notice stays, with what went wrong, so the person may try again.
    func deshacer() async {
        guard !deshaciendo, let a = aprendido, deshechaSeq != a.seq else { return }
        deshaciendo = true
        errorDeshacer = nil
        defer { deshaciendo = false }
        for e in a.entradas {
            if let texto = await borrarFila(e) {
                errorDeshacer = (a.seq, Textos.noSePudoDeshacer(texto))
                return
            }
        }
        deshechaSeq = a.seq
        // What is shown in Ajustes may have held them.
        palabras.removeAll { p in a.entradas.contains(p) }
        reglas.removeAll { r in a.entradas.contains(r) }
    }
}
