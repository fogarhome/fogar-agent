import FogarWire
import Foundation
import Observation

/// Some words and corrections to show and change: the person's (`Vocabulario`) or the home's.
@MainActor protocol Lexico: AnyObject {
    var estado: Vocabulario.Estado { get }
    var palabras: [WireVocabularyEntry] { get }
    var reglas: [WireVocabularyEntry] { get }
    var aviso: (kind: WireVocabularyKind, id: Int, texto: String)? { get }
    var borrador: Vocabulario.Borrador { get set }
    var anadiendo: Bool { get }
    var borrando: Set<WireVocabularyEntry> { get }
    var cuenta: Int { get }
    func cargar() async
    /// `nil`: added. Otherwise the sentence to show next to the field.
    func anadirPalabra(_ texto: String) async -> String?
    func anadirRegla(oido: String, escrito: String) async -> String?
    func borrar(_ e: WireVocabularyEntry) async
}

extension Vocabulario {
    func cargar() async { await cargar(limpiando: true) }
}

/// The home's words and corrections (`settings`): what its shared devices use. One per account.
@Observable
final class VocabularioHogar: Lexico {
    private(set) var estado = Vocabulario.Estado.sinPedir
    private(set) var palabras: [WireVocabularyEntry] = []
    private(set) var reglas: [WireVocabularyEntry] = []
    private(set) var aviso: (kind: WireVocabularyKind, id: Int, texto: String)?
    var borrador = Vocabulario.Borrador()
    private(set) var anadiendo = false
    private(set) var borrando: Set<WireVocabularyEntry> = []
    let cuenta: Int
    @ObservationIgnored private let pasarela: Pasarela
    @ObservationIgnored private var hogar: String?
    /// What was added and deleted here, in order: put again over a read that began before it.
    @ObservationIgnored private var cambios: [(fila: WireVocabularyEntry, alta: Bool)] = []

    init(_ p: Pasarela, cuenta: Int) { (pasarela, self.cuenta) = (p, cuenta) }

    private nonisolated struct Yo: Decodable { struct Hogar: Decodable { let id: String }; let home: Hogar }

    private nonisolated struct Fila: Decodable {
        let id: Int
        let term, from, to, source: String?
        func entrada(_ k: WireVocabularyKind) -> WireVocabularyEntry { .init(kind: k, id: id, term: term, from: from, to: to, learned: source == "learned") }
    }

    /// The rows stay while they are read again; a read that fails is only told when there are none.
    func cargar() async {
        if estado != .listo { estado = .cargando }
        do { try await leer() } catch { if estado != .listo { estado = .error(Self.texto(error)) } }
    }

    private func leer() async throws(FalloPasarela) {
        let id: String
        if let hogar { id = hogar } else { id = try await pasarela.leer(Yo.self, .me).home.id; hogar = id }
        let desde = cambios.count
        let p = try await filas(.homeTerms, .term, id), r = try await filas(.homeRules, .rule, id)
        (palabras, reglas, estado) = (p, r, .listo)
        for c in cambios[desde...] { poner(c.fila, alta: c.alta) }
    }

    private func cambiar(_ e: WireVocabularyEntry, alta: Bool) {
        cambios.append((e, alta))
        poner(e, alta: alta)
    }

    private func poner(_ e: WireVocabularyEntry, alta: Bool) {
        let k = e.kind == .term ? \VocabularioHogar.palabras : \.reglas
        self[keyPath: k].removeAll { $0.id == e.id }
        if alta { self[keyPath: k] = (self[keyPath: k] + [e]).sorted { $0.id < $1.id } }
    }

    private func filas(_ op: WireGatewayOp, _ k: WireVocabularyKind, _ id: String) async throws(FalloPasarela) -> [WireVocabularyEntry] {
        try await pasarela.leer([Suelto<Fila>].self, op, id: id).compactMap { $0.valor?.entrada(k) }.filter { Textos.entrada($0) != nil }.sorted { $0.id < $1.id }
    }

    func anadirPalabra(_ texto: String) async -> String? {
        switch Vocabulario.limpiar(texto, max: Vocabulario.palabraMaxBytes) {
        case .failure(let e): return Textos.textoNoValido(e)
        case .success(let t): return await anadir(.homeTermAdd, ["term": t]) { $0.palabras.contains { $0.term == t } }
        }
    }

    func anadirRegla(oido: String, escrito: String) async -> String? {
        switch (Vocabulario.limpiar(oido, max: Vocabulario.reglaMaxBytes), Vocabulario.limpiar(escrito, max: Vocabulario.reglaMaxBytes)) {
        case (.failure(let e), _), (_, .failure(let e)): return Textos.textoNoValido(e)
        case (.success(let de), .success(let a)): return await anadir(.homeRuleAdd, ["from": de, "to": a]) { $0.reglas.contains { $0.from == de && $0.to == a } }
        }
    }

    /// `esta`: whether the lists have it, asked after a cut that may have come once it was saved.
    private func anadir(_ op: WireGatewayOp, _ cuerpo: [String: String], esta: (VocabularioHogar) -> Bool) async -> String? {
        guard !anadiendo, let hogar else { return Textos.vocabulario(.busy) }
        anadiendo = true
        aviso = nil
        defer { anadiendo = false }
        do {
            let d = try await pasarela.pedir(op, id: hogar, cuerpo: cuerpo)
            // Its row now, not only if the read after it gets through.
            if let e = (try? JSONDecoder().decode(Fila.self, from: d))?.entrada(op == .homeTermAdd ? .term : .rule), Textos.entrada(e) != nil { cambiar(e, alta: true) }
            await cargar()
            return nil
        } catch {
            if error.incierta, (try? await leer()) != nil, esta(self) { return nil }
            return Self.texto(error)
        }
    }

    func borrar(_ e: WireVocabularyEntry) async {
        guard let hogar, borrando.insert(e).inserted else { return }
        aviso = nil
        defer { borrando.remove(e) }
        do {
            try await pasarela.pedir(e.kind == .term ? .homeTermDelete : .homeRuleDelete, id: hogar, sub: "\(e.id)")
        } catch {
            // Already gone is what was asked for.
            if case .rechazado(404, _) = error {} else {
                if error.incierta, (try? await leer()) != nil, !(palabras + reglas).contains(e) { return }
                aviso = (e.kind, e.id, Self.texto(error))
                return
            }
        }
        cambiar(e, alta: false)
    }

    private static func texto(_ f: FalloPasarela) -> String {
        guard case .rechazado(let estado, let codigo) = f else { return f.texto }
        return switch (estado, codigo) {
        case (_, "vocabulary_full"): "El vocabulario del hogar está lleno. Borra algo para añadir más."
        case (_, "rule_exists"), (_, "vocabulary_conflict"): "Ya hay una corrección para esas palabras con otro texto. Bórrala primero."
        case (_, "database_busy"): "Fogar está ocupado. Prueba dentro de un momento."
        case (422, _): Textos.vocabulario(.invalid)
        default: f.texto
        }
    }
}
