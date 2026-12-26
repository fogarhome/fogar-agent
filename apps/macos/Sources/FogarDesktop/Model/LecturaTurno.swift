import FogarWire

/// A piece of a turn as the thread draws it (`PiezaTurno`), with its text already read into
/// blocks: exactly `BloquesMarkdown.leer` of that text.
nonisolated enum PiezaLeida: Equatable, Sendable {
    case texto(String, [Bloque])
    case pasos([WireStep])
}

/// How much Markdown the thread's turns read: whole `BloquesMarkdown` passes and the UTF-8 bytes
/// handed to them. Counted for the tests (`RepintadoHiloTests`), like `MedidasConversacion`.
enum MedidasLectura {
    static var pasadas = 0
    static var bytes = 0

    fileprivate static func anotar(_ s: String) {
        pasadas += 1
        bytes += s.utf8.count
    }
}

/// One turn's reply read for the thread: `Pasos.piezas`, then `BloquesMarkdown.leer` on every text
/// piece, with the same result but less reading.
/// - With steps, `Pasos.piezas` reads the whole reply once to find where it may be cut (code,
///   tables, quotes), and the text pieces were then read again. Here that one pass also gives the
///   blocks of a text piece that is the whole reply (steps only at its start or its end: the usual
///   «tools first, then the answer»), so the reply is read once instead of twice.
/// - A text piece equal to one of the previous reading keeps its blocks: while a reply grows after
///   a step, the text before the step is not read again.
/// - The same reply and steps again (the row drawn again for another reason): nothing is read.
///
/// The thread's row keeps one per turn (`@State`). Only exact string equality reuses anything,
/// and `BloquesMarkdown` is a pure function of its text, so the blocks are always the ones a fresh
/// reading gives (checked on every prefix of a corpus by `RepintadoHiloTests`).
final class LecturaTurno {
    private var reply: String?
    private var pasos: [WireStep] = []
    private var piezas: [PiezaLeida] = []

    func leer(_ reply: String, _ pasos: [WireStep]) -> [PiezaLeida] {
        // Bytes, not `==`: String equality is canonical, and the steps' `at` are UTF-16 offsets.
        if let r = self.reply, reply.utf8.elementsEqual(r.utf8), pasos == self.pasos { return piezas }
        let nuevas = Self.piezas(reply, pasos, antes: piezas)
        self.reply = reply
        self.pasos = pasos
        piezas = nuevas
        return nuevas
    }

    /// `Pasos.piezas(reply, pasos)` with each text piece's blocks; `antes`: a previous reading
    /// whose text pieces may be reused. The cutting is `Pasos.piezas`'s own, step by step (it is
    /// private there, and the whole-reply pass it makes is needed here).
    static func piezas(_ reply: String, _ pasos: [WireStep], antes: [PiezaLeida] = []) -> [PiezaLeida] {
        guard !pasos.isEmpty else {
            if reply.allSatisfy(\.isWhitespace) { return [] }
            return [.texto(reply, bloques(reply, antes: antes, todo: nil))]
        }
        let tramos = BloquesMarkdown.tramos(reply)
        MedidasLectura.anotar(reply)
        let enteros: [Range<String.Index>] = tramos.compactMap { t in
            switch t.bloque {
            case .codigo, .tabla, .cita: t.rango
            case .parrafo, .titulo, .lista, .regla: nil
            }
        }
        let todo: [Bloque] = tramos.map(\.bloque)
        // A text piece, `nil` when blank; its blocks come from the whole pass when it is the
        // whole reply (then it is the very string that pass read).
        func texto(_ r: Range<String.Index>) -> PiezaLeida? {
            let s = reply[r]
            if s.allSatisfy(\.isWhitespace) { return nil }
            let entero = r.lowerBound == reply.startIndex && r.upperBound == reply.endIndex
            let t = String(s)
            return PiezaLeida.texto(t, bloques(t, antes: antes, todo: entero ? todo : nil))
        }
        let largo = reply.utf16.count
        // Stable by position: steps keep their start order within one place.
        let grupos = Dictionary(grouping: pasos) { min(Int($0.at), largo) }
        var salida: [PiezaLeida] = []
        var desde = reply.startIndex
        for at in grupos.keys.sorted() {
            let hasta = max(corte(reply, at, enteros: enteros), desde)
            if let t = texto(desde..<hasta) { salida.append(t) }
            desde = hasta
            // Steps that land on the same cut go in one group.
            if case .pasos(let previos)? = salida.last {
                salida[salida.count - 1] = .pasos(previos + (grupos[at] ?? []))
            } else {
                salida.append(.pasos(grupos[at] ?? []))
            }
        }
        if let t = texto(desde..<reply.endIndex) { salida.append(t) }
        return salida
    }

    /// The blocks of `t`: the whole pass's (`todo`) when `t` is the whole reply, a previous
    /// piece's when its text is the same, else read now.
    private static func bloques(_ t: String, antes: [PiezaLeida], todo: [Bloque]?) -> [Bloque] {
        if let todo { return todo }
        for case .texto(let s, let b) in antes where s.utf8.elementsEqual(t.utf8) { return b }
        MedidasLectura.anotar(t)
        return BloquesMarkdown.leer(t)
    }

    // `Pasos.corte` and its helpers (private there), unchanged.

    private static func esSalto(_ c: Character) -> Bool { c == "\n" || c == "\r\n" }

    private static func finDeLinea(_ s: String, _ i: String.Index) -> String.Index {
        s[i...].firstIndex(where: esSalto).map { s.index(after: $0) } ?? s.endIndex
    }

    /// Where a step at `utf16` cuts the reply: never inside a character, a line (a link, a bold
    /// run) or a block of `enteros`: on to the end of its line, and past the block when it falls
    /// inside one.
    private static func corte(_ s: String, _ utf16: Int, enteros: [Range<String.Index>]) -> String.Index {
        var i = s.utf16.index(s.startIndex, offsetBy: utf16)
        while i > s.startIndex, i.samePosition(in: s) == nil { i = s.utf16.index(before: i) }
        if i > s.startIndex, !esSalto(s[s.index(before: i)]) { i = finDeLinea(s, i) }
        if let v = enteros.first(where: { $0.lowerBound < i && i < $0.upperBound }) { i = v.upperBound }
        return i
    }
}
