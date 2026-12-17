import FogarWire
import Foundation
import Testing
@testable import FogarDesktop

nonisolated func palabraDe(_ id: Int, _ texto: String, aprendida: Bool = true) -> WireVocabularyEntry {
    WireVocabularyEntry(kind: .term, id: id, term: texto, from: nil, to: nil, learned: aprendida)
}

nonisolated func reglaDe(_ id: Int, _ oido: String, _ escrito: String, aprendida: Bool = true) -> WireVocabularyEntry {
    WireVocabularyEntry(kind: .rule, id: id, term: nil, from: oido, to: escrito, learned: aprendida)
}

nonisolated func rechazoVocabulario(_ r: WireVocabularyFailure) -> WireResponse {
    .vocabularyRefused(WireVocabularyRefused(reason: r))
}

/// The requests of one kind the fake agent saw.
nonisolated func borrados(_ registro: Registro) -> [WireRequest] {
    registro.pedidos.filter { if case .deleteVocabulary = $0 { true } else { false } }
}

nonisolated func altas(_ registro: Registro) -> [WireRequest] {
    registro.pedidos.filter {
        switch $0 {
        case .addVocabularyTerm, .addVocabularyRule: true
        default: false
        }
    }
}

/// A conversation agent that hands the four vocabulary requests to `vocabulario` (and writes them
/// down); everything else is `agenteConversacion`'s.
nonisolated func agenteVocabulario(_ registro: Registro, inicial: WireConversation = vista(),
                                   vocabulario: @escaping @Sendable (WireRequest) -> WireResponse) -> @Sendable (WireRequest) -> [WireResponse] {
    let base = agenteConversacion(registro, inicial: inicial)
    return { req in
        switch req {
        case .listVocabulary, .addVocabularyTerm, .addVocabularyRule, .deleteVocabulary:
            registro.anotar(req)
            return [vocabulario(req)]
        default:
            return base(req)
        }
    }
}

/// The words, the notice and the copy: what needs no socket.
@Suite struct VocabularioReglas {
    @Test func elAvisoDiceLoAprendido() {
        let main = palabraDe(1, "main")
        let mina = reglaDe(2, "mina", "main")
        #expect(Textos.aprendido([main]) == "Aprendido: main")
        #expect(Textos.aprendido([mina]) == "Aprendido: mina → main")
        // A few are listed; many are counted.
        #expect(Textos.aprendido([main, mina]) == "Aprendido: main, mina → main")
        #expect(Textos.aprendido((1...Textos.aprendidoListadoMax).map { palabraDe($0, "p\($0)") }) == "Aprendido: p1, p2, p3")
        #expect(Textos.aprendido((1...5).map { palabraDe($0, "p\($0)") }) == "Aprendido: 5 palabras y reglas")
        #expect(Textos.aprendido([]) == nil)
        // A row without its text is never read out.
        #expect(Textos.aprendido([WireVocabularyEntry(kind: .rule, id: 3, term: nil, from: "mina", to: nil, learned: true)]) == nil)
    }

    /// Each `seq` is shown once; a later one, with more entries, replaces it.
    @Test func cadaSeqSeEnsenaUnaVez() {
        let main = palabraDe(1, "main")
        let mina = reglaDe(2, "mina", "main")
        let primero = WireLearned(seq: 3, entries: [main])
        #expect(Vocabulario.noticia(primero, descartada: nil)?.texto == "Aprendido: main")
        #expect(Vocabulario.noticia(primero, descartada: 3) == nil, "undone or already shown")
        let segundo = WireLearned(seq: 4, entries: [main, mina])
        let nuevo = Vocabulario.noticia(segundo, descartada: 3)
        #expect(nuevo?.seq == 4 && nuevo?.entradas == [main, mina] && nuevo?.texto == "Aprendido: main, mina → main")
        #expect(Vocabulario.noticia(nil, descartada: nil) == nil)
    }

    @Test func lasPalabrasSeValidanAntesDeEnviarse() {
        #expect(Vocabulario.limpiar("  main \n", max: Vocabulario.palabraMaxBytes) == .success("main"))
        #expect(Vocabulario.limpiar("   ", max: Vocabulario.palabraMaxBytes) == .failure(.vacio))
        let justa = String(repeating: "a", count: Vocabulario.palabraMaxBytes)
        #expect(Vocabulario.limpiar(justa, max: Vocabulario.palabraMaxBytes) == .success(justa))
        #expect(Vocabulario.limpiar(justa + "a", max: Vocabulario.palabraMaxBytes) == .failure(.largo))
        // Bytes, not letters: 21 «ñ» are 21 letters and 42 bytes.
        #expect(Vocabulario.limpiar(String(repeating: "ñ", count: 21), max: Vocabulario.palabraMaxBytes) == .failure(.largo))
        #expect(Vocabulario.limpiar(String(repeating: "ñ", count: 20), max: Vocabulario.palabraMaxBytes) == .success(String(repeating: "ñ", count: 20)))
        #expect(Vocabulario.limpiar(String(repeating: "a", count: Vocabulario.reglaMaxBytes), max: Vocabulario.reglaMaxBytes).isSuccess)
        #expect(Vocabulario.limpiar(String(repeating: "a", count: Vocabulario.reglaMaxBytes + 1), max: Vocabulario.reglaMaxBytes) == .failure(.largo))
        #expect(Textos.textoNoValido(.vacio) == "Escribe algo antes de añadirlo.")
        #expect(Textos.textoNoValido(.largo) == "Es demasiado largo. Acórtalo un poco.")
    }

    @Test func cadaMotivoTieneSuFrase() {
        #expect(Textos.vocabulario(.unsupported) == "Este gateway todavía no aprende vocabulario.")
        #expect(Textos.vocabulario(.personRequired) == "Entra con tu cuenta para ver tu vocabulario.")
        #expect(Textos.vocabulario(.tooManyWrites) == "Espera un momento.")
        #expect(Textos.vocabulario(.notReady) == "No hay conexión con el gateway.")
        let todos: [WireVocabularyFailure] = [.unsupported, .personRequired, .tooManyWrites, .full, .conflict, .invalid,
                                              .missingScope, .notReady, .busy]
        #expect(Set(todos.map(Textos.vocabulario)).count == todos.count, "no two reasons share a sentence")
        #expect(Textos.noSePudoDeshacer("Espera un momento.") == "No se pudo deshacer. Espera un momento.")
    }

    @Test func laFilaDiceSuTexto() {
        #expect(Textos.entrada(palabraDe(1, "main")) == "main")
        #expect(Textos.entrada(reglaDe(2, "mina", "main")) == "mina → main")
        #expect(Textos.entrada(WireVocabularyEntry(kind: .term, id: 3, term: nil, from: nil, to: nil, learned: false)) == nil)
    }
}

extension Result {
    var isSuccess: Bool { if case .success = self { true } else { false } }
}

/// The notice and the list against an agent over a real socket.
@Suite(.serialized) struct VocabularioPorElSocket {
    /// C4: one notice with a word and a rule; «Deshacer» deletes both, by their kind and id; it stays
    /// until it is closed, and does not come back.
    @Test func deshacerBorraTodoLoDelAviso() async throws {
        let registro = Registro()
        let aprendido = WireLearned(seq: 4, entries: [palabraDe(7, "main"), reglaDe(9, "mina", "main")])
        let agent = try FakeAgent(agenteVocabulario(registro, inicial: vista(aprendido: aprendido)) { _ in .vocabularyDeleted })
        let (link, _) = try await conectar(agent)
        defer { link.stop() }
        let voc = Vocabulario(link: link)
        #expect(await esperar { voc.aprendido?.seq == 4 })
        #expect(voc.aprendido?.texto == "Aprendido: main, mina → main", "one notice for both")
        await voc.deshacer()
        #expect(borrados(registro) == [.deleteVocabulary(WireDeleteVocabulary(kind: .term, id: 7)),
                                       .deleteVocabulary(WireDeleteVocabulary(kind: .rule, id: 9))])
        #expect(voc.deshechaSeq == 4 && voc.errorDeshacer == nil)
        // «Deshecho» is shown (the notice is still there), then it is closed for good.
        #expect(voc.aprendido?.seq == 4)
        voc.cerrar(4)
        #expect(voc.aprendido == nil)
        await voc.deshacer()
        #expect(borrados(registro).count == 2, "nothing left to undo")
    }

    /// A partial failure (the word goes, the rule is refused) keeps the notice, says why, and trying
    /// again goes through the whole snapshot (a row already gone is quiet, so repeating is safe).
    @Test func deshacerRechazadoSeVuelveAIntentar() async throws {
        let registro = Registro()
        let aprendido = WireLearned(seq: 2, entries: [palabraDe(7, "main"), reglaDe(9, "mina", "main")])
        let agent = try FakeAgent(agenteVocabulario(registro, inicial: vista(aprendido: aprendido)) { req in
            // The first delete of the rule is refused; the word's goes through every time.
            if case .deleteVocabulary(let d) = req, d.kind == .rule, registro.cuantos(req) == 1 {
                return rechazoVocabulario(.tooManyWrites)
            }
            return .vocabularyDeleted
        })
        let (link, _) = try await conectar(agent)
        defer { link.stop() }
        let voc = Vocabulario(link: link)
        #expect(await esperar { voc.aprendido != nil })
        await voc.deshacer()
        #expect(borrados(registro) == [.deleteVocabulary(WireDeleteVocabulary(kind: .term, id: 7)),
                                       .deleteVocabulary(WireDeleteVocabulary(kind: .rule, id: 9))],
                "the word went, the rule was refused, and it stops there")
        #expect(voc.errorDeshacer?.seq == 2 && voc.errorDeshacer?.texto == "No se pudo deshacer. Espera un momento.")
        #expect(voc.deshechaSeq == nil && voc.aprendido?.seq == 2, "the notice stays")
        await voc.deshacer()
        #expect(borrados(registro).count == 4, "the word again (already gone, quiet) and the rule, now accepted")
        #expect(voc.deshechaSeq == 2 && voc.errorDeshacer == nil)
    }

    /// C5: the list shows what the gateway lists; delete sends the `DELETE` and drops the row; an add
    /// is checked first (nothing is sent for a bad text) and then goes trimmed.
    @Test func laListaSeLeeSeBorraYSeAmplia() async throws {
        let registro = Registro()
        let palabras = [palabraDe(1, "main"), palabraDe(2, "Fogar", aprendida: false)]
        let reglas = [reglaDe(3, "mina", "main")]
        let agent = try FakeAgent(agenteVocabulario(registro) { req in
            switch req {
            case .listVocabulary(let l): .vocabularyList(WireVocabularyList(kind: l.kind, entries: l.kind == .term ? palabras : reglas))
            case .addVocabularyTerm(let t): .vocabularyAdded(palabraDe(8, t.term, aprendida: false))
            case .addVocabularyRule(let r): .vocabularyAdded(reglaDe(9, r.from, r.to, aprendida: false))
            default: .vocabularyDeleted
            }
        })
        let (link, _) = try await conectar(agent)
        defer { link.stop() }
        let voc = Vocabulario(link: link)
        await voc.cargar()
        #expect(voc.estado == .listo && voc.palabras == palabras && voc.reglas == reglas)

        await voc.borrar(palabras[0])
        #expect(borrados(registro) == [.deleteVocabulary(WireDeleteVocabulary(kind: .term, id: 1))])
        #expect(voc.palabras == [palabras[1]] && voc.reglas == reglas && voc.aviso == nil)

        #expect(await voc.anadirPalabra("   ") == "Escribe algo antes de añadirlo.")
        #expect(await voc.anadirPalabra(String(repeating: "a", count: 41)) == "Es demasiado largo. Acórtalo un poco.")
        #expect(await voc.anadirRegla(oido: "mina", escrito: "") == "Escribe algo antes de añadirlo.")
        #expect(altas(registro).isEmpty, "a bad text is never sent")

        #expect(await voc.anadirPalabra("  Lugo ") == nil)
        #expect(altas(registro) == [.addVocabularyTerm(WireAddTerm(term: "Lugo"))])
        #expect(voc.palabras.first?.term == "Lugo", "the new row is on top")
        #expect(await voc.anadirRegla(oido: " mina ", escrito: "main") == nil)
        #expect(altas(registro).last == .addVocabularyRule(WireAddRule(from: "mina", to: "main")))
        #expect(voc.reglas.first?.id == 9)
    }

    /// C5: every reason the gateway gives has its own sentence in the list; a refused add or delete
    /// says why next to what was done and changes nothing.
    @Test func losErroresDeLaListaSeDicenPorMotivo() async throws {
        let registro = Registro()
        let agent = try FakeAgent(agenteVocabulario(registro) { req in
            switch req {
            case .listVocabulary(let l) where l.kind == .term: rechazoVocabulario(.unsupported)
            case .listVocabulary: .vocabularyList(WireVocabularyList(kind: .rule, entries: []))
            case .addVocabularyTerm: rechazoVocabulario(.full)
            default: rechazoVocabulario(.tooManyWrites)
            }
        })
        let (link, _) = try await conectar(agent)
        defer { link.stop() }
        let voc = Vocabulario(link: link)
        await voc.cargar()
        #expect(voc.estado == .error("Este gateway todavía no aprende vocabulario."))
        #expect(voc.palabras.isEmpty && voc.reglas.isEmpty)
        #expect(await voc.anadirPalabra("main") == Textos.vocabulario(.full))
        #expect(voc.palabras.isEmpty)
        let fila = palabraDe(1, "main")
        await voc.borrar(fila)
        #expect(voc.aviso == "Espera un momento.")
    }

    /// Without an agent the list says so, in its own words, and never stays «cargando».
    @Test func sinAgenteLaListaDiceQueNo() async {
        let link = ConversationLink(socketPath: NSTemporaryDirectory() + "fogar-t-sin-agente/a.sock", verificacion: .rutaYUsuario)
        let voc = Vocabulario(link: link)
        await voc.cargar()
        guard case .error(let texto) = voc.estado else { Issue.record("not an error: \(voc.estado)"); return }
        #expect(!texto.isEmpty)
        #expect(voc.aprendido == nil, "nothing to undo without a connection")
    }
}
