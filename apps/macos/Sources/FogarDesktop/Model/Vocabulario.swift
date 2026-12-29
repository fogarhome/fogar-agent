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
final class Vocabulario: Lexico {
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

    struct Borrador: Equatable {
        var palabra = ""
        var oido = ""
        var escrito = ""
    }

    /// `fogar_ports::ipc::VOCABULARY_TERM_MAX_BYTES` and `VOCABULARY_RULE_MAX_BYTES`.
    static let palabraMaxBytes = 40
    static let reglaMaxBytes = 60
    /// A gateway call (the agent's `http_timeout` plus queueing, ~15 s): a little longer here.
    static let plazo = Duration.seconds(20)
    /// How long «Deshecho» stays before the notice goes.
    static let plazoDeshecho = Duration.seconds(3)

    let link: ConversationLink

    /// Bumped when the account changes: an answer to the one before is dropped, and the view starts
    /// over (its half-typed fields too).
    private(set) var cuenta = 0

    // MARK: The list

    private(set) var estado: Estado = .sinPedir
    /// In the gateway's order (by row id, so a new row is last).
    private(set) var palabras: [WireVocabularyEntry] = []
    private(set) var reglas: [WireVocabularyEntry] = []
    /// One sentence about the last delete that did not go through, and its row
    /// (cleared by the next add or delete). A refused add is the sentence `anadirPalabra` returns.
    private(set) var aviso: (kind: WireVocabularyKind, id: Int, texto: String)?
    /// What is typed in the page and not added yet: here, so leaving it keeps the text and another
    /// account does not find it.
    var borrador = Borrador()
    /// An add is on its way (one at a time), and the rows whose delete is.
    private(set) var anadiendo = false
    private(set) var borrando: Set<WireVocabularyEntry> = []

    // MARK: The notice

    /// The last notice the person is done with (undone, or its «Deshecho» shown): `seq` is shown
    /// once. Forgotten when the view holds no notice (`avisoCambio`), so an agent restart that numbers
    /// a new one from 1 again is not taken for it; at most one notice, until the next event.
    private(set) var descartada: Int?
    /// «Deshacer» is on its way, what went wrong with it (and for which notice), and the notice it undid.
    private(set) var deshaciendo = false
    private(set) var errorDeshacer: (seq: Int, texto: String)?
    private(set) var deshechaSeq: Int?
    /// The notice «Deshacer» works on, and then the «Deshecho» that stays a moment: the agent drops
    /// a notice from its view as soon as its last row is deleted, so it is kept here until `cerrar`.
    private var retenida: Aprendido?

    /// A read of both lists is on its way (it runs in a task of its own, so a view going away
    /// does not cancel it), and whether another was asked meanwhile (and whether that one clears).
    private var lectura: Task<Void, Never>?
    private var otraVez = false
    private var otraLimpia = false
    /// Goes up with every add and delete that went through.
    private var hechos = 0

    init(link: ConversationLink) {
        self.link = link
    }

    /// The agent's conversation connection is up (and with it, a link to ask the gateway through).
    var vivo: Bool { link.enlace == .viva }

    /// Signed out, or another account: the words, the notice and what went wrong with them were
    /// that person's. `descartada` stays: a late view still carrying their notice must not show it.
    func olvidarCuenta() {
        cuenta += 1
        estado = .sinPedir
        palabras = []
        reglas = []
        aviso = nil
        borrador = Borrador()
        retenida = nil
        deshechaSeq = nil
        errorDeshacer = nil
    }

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

    /// The agent's `learned`, while connected (a stale view cannot be undone); the notice being
    /// undone (or just undone) while the view no longer holds it. Read from the view's header,
    /// which a streamed token does not change (`ConversationLink.cabecera`).
    var aprendido: Aprendido? {
        guard vivo else { return nil }
        return Self.noticia(link.cabecera?.learned, descartada: descartada) ?? retenida
    }

    /// Changes with every learned event (Ajustes reads the list again); `nil`: the view holds none.
    var seqAprendido: Int? { link.cabecera?.learned?.seq }

    /// The notice is done with: it does not come back.
    func cerrar(_ seq: Int) {
        if link.cabecera?.learned?.seq == seq { descartada = seq }
        if retenida?.seq == seq { retenida = nil }
        if deshechaSeq == seq { deshechaSeq = nil }
    }

    /// The view's notice changed (`seqAprendido`). `nil`: it holds none any more, so the next one is
    /// new whatever its number. Another number: the notice kept for «Deshecho» is not on show again.
    func avisoCambio(_ seq: Int?) {
        if seq == nil {
            descartada = nil
            errorDeshacer = nil
        } else if let r = retenida, r.seq != seq {
            retenida = nil
            if deshechaSeq == r.seq { deshechaSeq = nil }
        }
    }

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

    /// Reads both lists again. `limpiando`: what was shown is dropped first (it may be another
    /// account's) and the list says «cargando»; otherwise (the gateway learned something) the rows
    /// stay, and both lists are swapped for the new ones once both have answered. A read asked while
    /// one is on its way is not dropped: it runs right after (clearing if either asked to).
    func cargar(limpiando: Bool = true) async {
        if let t = lectura {
            otraVez = true
            otraLimpia = otraLimpia || limpiando
            await t.value
            return
        }
        let t = Task {
            var limpiar = limpiando
            while true {
                await leer(limpiando: limpiar)
                guard otraVez else { break }
                limpiar = otraLimpia
                otraVez = false
                otraLimpia = false
            }
            lectura = nil
        }
        lectura = t
        await t.value
    }

    /// One read of both lists. A quiet one that fails changes nothing (the rows are still what the
    /// gateway last said); a quiet one before the first answer is a full one.
    /// One that an add or a delete crossed may not have it: it is thrown away and asked again.
    private func leer(limpiando: Bool) async {
        let de = cuenta, antes = hechos
        let callada = !limpiando && estado == .listo
        if !callada {
            estado = .cargando
            palabras = []
            reglas = []
            aviso = nil
        }
        var nuevasPalabras: [WireVocabularyEntry] = []
        var nuevasReglas: [WireVocabularyEntry] = []
        for kind in [WireVocabularyKind.term, .rule] {
            let respuesta = await pedir(.listVocabulary(WireListVocabulary(kind: kind)))
            guard cuenta == de else { return }
            switch respuesta {
            case .ok(.vocabularyList(let l)) where l.kind == kind:
                let filas = l.entries.filter { $0.kind == kind && Textos.entrada($0) != nil }
                if kind == .term { nuevasPalabras = filas } else { nuevasReglas = filas }
            case .ok:
                if !callada { estado = .error(Textos.fallo(CommandError.unexpected)) }
                return
            case .no(let texto):
                if !callada { estado = .error(texto) }
                return
            }
        }
        guard hechos == antes else { return otraVez = true }
        palabras = nuevasPalabras
        reglas = nuevasReglas
        estado = .listo
    }

    /// The row is gone (deleted): out of both lists, by kind and id.
    private func quitar(_ e: WireVocabularyEntry) {
        hechos += 1
        palabras.removeAll { $0.kind == e.kind && $0.id == e.id }
        reglas.removeAll { $0.kind == e.kind && $0.id == e.id }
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
        let de = cuenta
        anadiendo = true
        aviso = nil
        defer { anadiendo = false }
        let respuesta = await pedir(r)
        guard cuenta == de else { return nil }
        switch respuesta {
        case .ok(.vocabularyAdded(let e)):
            // Added twice, or already there: the gateway answers the row it has (a learned one
            // the person typed is now theirs), where the list already has it. A new row goes last:
            // the gateway lists by id.
            hechos += 1
            guard Textos.entrada(e) != nil else { return Textos.fallo(CommandError.unexpected) }
            if e.kind == .term {
                if let i = palabras.firstIndex(where: { $0.id == e.id }) { palabras[i] = e } else { palabras.append(e) }
            } else {
                if let i = reglas.firstIndex(where: { $0.id == e.id }) { reglas[i] = e } else { reglas.append(e) }
            }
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
        let de = cuenta
        borrando.insert(e)
        aviso = nil
        defer { borrando.remove(e) }
        let error = await borrarFila(e)
        guard cuenta == de else { return }
        if let texto = error {
            aviso = (e.kind, e.id, texto)
            return
        }
        quitar(e)
    }

    /// «Deshacer» on the notice: every entry in it is deleted (a row already gone is quiet, so
    /// trying again after a refusal repeats nothing that matters), and each one that is gone leaves
    /// the lists of Ajustes at once. Stops at the first refusal; the notice stays (the agent has
    /// dropped what was deleted from it), with what went wrong, so the person may try again.
    func deshacer() async {
        guard !deshaciendo, let a = aprendido, deshechaSeq != a.seq else { return }
        let de = cuenta
        deshaciendo = true
        errorDeshacer = nil
        retenida = a
        defer { deshaciendo = false }
        for e in a.entradas {
            let error = await borrarFila(e)
            guard cuenta == de else { return }
            if let texto = error {
                errorDeshacer = (a.seq, Textos.noSePudoDeshacer(texto))
                retenida = nil
                return
            }
            quitar(e)
        }
        deshechaSeq = a.seq
    }
}
