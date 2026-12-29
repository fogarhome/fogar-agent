import FogarWire
import Foundation

/// A turn as the thread draws it: its reply cut where its steps fold in, like the panel's
/// `replyPieces`.
enum PiezaTurno: Equatable {
    case texto(String)
    case pasos([WireStep])
}

/// What `step_io` gave for an unfolded step.
enum TextosPaso: Equatable {
    case textos(WireStepIo)
    /// The agent no longer keeps them (shed by its budget, or an older page's step).
    case sinTextos
    /// No answer (timeout, connection): unfolding again asks again.
    case fallo
}

enum Pasos {
    /// The id `step_io` names a turn by: its live run, else its history id.
    static func turno(_ t: WireTurn) -> String { t.turn_id.isEmpty ? (t.history_id ?? "") : t.turn_id }

    /// The reply in pieces: each group of steps at its `at` (UTF-16 units, clamped to the reply,
    /// moved on to a place Markdown can cut), the text between them. No blank text piece.
    static func piezas(_ reply: String, _ pasos: [WireStep]) -> [PiezaTurno] {
        let texto: (Substring) -> PiezaTurno? = { $0.allSatisfy(\.isWhitespace) ? nil : .texto(String($0)) }
        guard !pasos.isEmpty else { return texto(reply[...]).map { [$0] } ?? [] }
        let largo = reply.utf16.count
        // Stable by position: steps keep their start order within one place.
        let grupos = Dictionary(grouping: pasos) { min(Int($0.at), largo) }
        let enteros = Self.enteros(reply)
        var salida: [PiezaTurno] = []
        var desde = reply.startIndex
        for at in grupos.keys.sorted() {
            let hasta = max(corte(reply, at, enteros: enteros), desde)
            if let t = texto(reply[desde..<hasta]) { salida.append(t) }
            desde = hasta
            // Steps that land on the same cut go in one group.
            if case .pasos(let antes)? = salida.last {
                salida[salida.count - 1] = .pasos(antes + (grupos[at] ?? []))
            } else {
                salida.append(.pasos(grupos[at] ?? []))
            }
        }
        if let t = texto(reply[desde...]) { salida.append(t) }
        return salida
    }

    /// The blocks that only read whole: code, tables and quotes. A list goes on after a step.
    private static func enteros(_ s: String) -> [Range<String.Index>] {
        BloquesMarkdown.tramos(s).compactMap { t in
            switch t.bloque {
            case .codigo, .tabla, .cita: t.rango
            case .parrafo, .titulo, .lista, .regla: nil
            }
        }
    }

    private static func esSalto(_ c: Character) -> Bool { c == "\n" || c == "\r\n" }

    private static func finDeLinea(_ s: String, _ i: String.Index) -> String.Index {
        s[i...].firstIndex(where: esSalto).map { s.index(after: $0) } ?? s.endIndex
    }

    /// Where a step at `utf16` cuts the reply: never inside a character, a line (a link, a
    /// bold run) or a block of `enteros`, so each piece reads as Markdown on its own: on to the end
    /// of its line, and past the block when it falls inside one.
    private static func corte(_ s: String, _ utf16: Int, enteros: [Range<String.Index>]) -> String.Index {
        var i = s.utf16.index(s.startIndex, offsetBy: utf16)
        while i > s.startIndex, i.samePosition(in: s) == nil { i = s.utf16.index(before: i) }
        if i > s.startIndex, !esSalto(s[s.index(before: i)]) { i = finDeLinea(s, i) }
        if let v = enteros.first(where: { $0.lowerBound < i && i < $0.upperBound }) { i = v.upperBound }
        return i
    }

    /// The step's name as shown: the tool's own name when it is a plain identifier.
    static func nombre(_ p: WireStep) -> String {
        p.name.flatMap(Textos.nombreSeguro) ?? "Herramienta"
    }

    /// Its state in words. A step still running in a finished turn (`fin`) never ended.
    static func estado(_ p: WireStep, fin: WireOutcome?) -> String {
        switch p.state {
        case .running:
            switch fin {
            case nil: "en marcha"
            case .done?: "sin terminar"
            case .cancelled?, .replaced?: "cancelado"
            default: "cortado"
            }
        case .done: "hecho"
        case .failed: "ha fallado"
        }
    }

    /// Steps as rows: more than five done in a row fold into one («7 pasos hechos»); one that
    /// failed or still runs is always in sight.
    static func filas(_ pasos: [WireStep]) -> [[WireStep]] {
        var salida: [[WireStep]] = []
        for tramo in pasos.reduce(into: [[WireStep]](), { r, p in
            if p.state == .done, r.last?.last?.state == .done { r[r.count - 1].append(p) } else { r.append([p]) }
        }) {
            if tramo.count > 5 { salida.append(tramo) } else { salida += tramo.map { [$0] } }
        }
        return salida
    }

    /// «120 ms», «1,4 s», «2 min 5 s».
    static func duracion(_ ms: UInt32) -> String {
        switch ms {
        case ..<1000: "\(ms) ms"
        case ..<60_000: (Double(ms) / 1000).formatted(segundos) + " s"
        default: "\(ms / 60_000) min \(ms % 60_000 / 1000) s"
        }
    }

    /// The seconds of `duracion`, always in Spanish whatever the Mac's language: built once, not
    /// per step row and evaluation (a `Locale` and a format style each time). Main-actor isolated,
    /// like the rest of `Pasos` (the target's default isolation).
    private static let segundos: FloatingPointFormatStyle<Double> =
        .number.precision(.fractionLength(0...1)).locale(Locale(identifier: "es_ES"))
}

extension Conversacion {
    /// `entradaSalida` for who only has the turn's id (`Pasos.turno`), all it reads of the turn.
    func entradaSalida(_ idTurno: String, paso: UInt32) async -> TextosPaso {
        await entradaSalida(WireTurn(turn_id: idTurno, source: .mine, by_name: nil, by_self: true, reply: "", progress: nil,
                                     tool: nil, outcome: nil, error_code: nil, history_id: nil, steps: []), paso: paso)
    }
}
