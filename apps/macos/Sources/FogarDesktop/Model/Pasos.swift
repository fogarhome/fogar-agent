import FogarWire
import Foundation

/// A turn as the thread draws it: its reply cut where its steps fold in, like the panel's
/// `replyPieces`.
enum PiezaTurno: Equatable {
    case texto(String)
    case pasos([WireStep])
}

enum Pasos {
    /// The reply in pieces: each group of steps at its `at` (UTF-16 units, clamped to the reply,
    /// moved back to a whole character), the text between them. No empty text piece.
    static func piezas(_ reply: String, _ pasos: [WireStep]) -> [PiezaTurno] {
        guard !pasos.isEmpty else { return reply.isEmpty ? [] : [.texto(reply)] }
        let largo = reply.utf16.count
        // Stable by position: steps keep their start order within one place.
        let grupos = Dictionary(grouping: pasos) { min(Int($0.at), largo) }
        var salida: [PiezaTurno] = []
        var desde = reply.startIndex
        for at in grupos.keys.sorted() {
            let hasta = entero(reply, at)
            if desde < hasta { salida.append(.texto(String(reply[desde..<hasta]))) }
            if hasta > desde { desde = hasta }
            salida.append(.pasos(grupos[at] ?? []))
        }
        if desde < reply.endIndex { salida.append(.texto(String(reply[desde...]))) }
        return salida
    }

    /// The index `utf16` units in, moved back to the start of the character it falls in.
    private static func entero(_ s: String, _ utf16: Int) -> String.Index {
        var i = s.utf16.index(s.startIndex, offsetBy: utf16)
        while i > s.startIndex, i.samePosition(in: s) == nil { i = s.utf16.index(before: i) }
        return i
    }

    /// The step's name as shown: the tool's own name when it is a plain identifier.
    static func nombre(_ p: WireStep) -> String {
        p.name.flatMap(Textos.nombreSeguro) ?? "Herramienta"
    }

    /// Its state in words. A step still running in a finished turn never ended.
    static func estado(_ p: WireStep, turnoAcabado: Bool) -> String {
        switch p.state {
        case .running: turnoAcabado ? "sin terminar" : "en curso"
        case .done: "hecho"
        case .failed: "falló"
        }
    }

    /// «120 ms», «1,4 s», «2 min 5 s».
    static func duracion(_ ms: UInt32) -> String {
        switch ms {
        case ..<1000: "\(ms) ms"
        case ..<60_000: (Double(ms) / 1000).formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "es_ES"))) + " s"
        default: "\(ms / 60_000) min \(ms % 60_000 / 1000) s"
        }
    }
}
