/// A CSV as columns that line up in a fixed type, a row in a line. Only how it is seen: saved, it is
/// the file that came. In one pass, whatever it brings, and only for as many cells as there are.
/// shortcut: every character counts as one wide (an emoji or a Chinese one is two); draw a real table when it bothers somebody.
nonisolated enum TablaCSV {
    /// A longer cell goes past its column, and with it its row; the others stay.
    static let anchoMax = 32
    /// A longer row takes the system too long to lay out in one line.
    static let filaMax = 20_000
    static let total = 4 * ContenidoVisor.maxTexto

    /// Nil: it does not read as a CSV, or it would be too large; better as it is.
    static func columnas(_ s: String, cortado: Bool) -> String? {
        guard let sep = separador(s), let filas = filas(s, sep, cortado: cortado) else { return nil }
        let largos = filas.map { $0.map(\.count) }
        var anchos: [Int] = []
        for f in largos {
            for (i, n) in f.enumerated() {
                if i == anchos.count { anchos.append(0) }
                anchos[i] = max(anchos[i], min(n, anchoMax))
            }
        }
        var r = "", van = 0
        for (f, l) in zip(filas, largos) {
            var fila = 0
            for (i, celda) in f.enumerated() {
                let hueco = i + 1 < f.count ? max(0, anchos[i] - l[i]) + 2 : 0
                fila += celda.utf16.count + hueco
                guard fila <= filaMax, van + fila <= total else { return nil }
                r += celda
                r += String(repeating: " ", count: hueco)
            }
            r += "\n"
            van += fila + 1
        }
        return r
    }

    /// The most frequent of the first row, out of quotes. Nil: there is only one column.
    private static func separador(_ s: String) -> Unicode.Scalar? {
        var veces: [Unicode.Scalar: Int] = [:], entre = false
        for x in s.unicodeScalars {
            if x == "\"" { entre.toggle() } else if entre { continue } else if x == "\n" || x == "\r" { break }
            else if [";", "\t", ","].contains(x) { veces[x, default: 0] += 1 }
        }
        // Level, as in «día;4,2»: the comma is a decimal's.
        return [";", "\t", ","].filter { veces[$0] != nil }.max { veces[$0]! < veces[$1]! || (veces[$0]! == veces[$1]! && $0 == ",") }
    }

    /// Nil: some quotes are never closed. In a file that is cut, the cut closes them.
    private static func filas(_ s: String, _ sep: Unicode.Scalar, cortado: Bool) -> [[String]]? {
        var filas: [[String]] = [], fila: [String] = [], celda = String.UnicodeScalarView(), entre = false
        var it = s.unicodeScalars.makeIterator(), sigue = it.next()
        while let x = sigue {
            sigue = it.next()
            if x == "\r", sigue == "\n" { continue }
            if x == "\"", entre, sigue == "\"" {
                celda.append(x)
                sigue = it.next()
            } else if x == "\"", entre || celda.isEmpty {
                entre.toggle()
            } else if x == sep, !entre {
                fila.append(String(celda))
                celda = .init()
            } else if x == "\n" || x == "\r", !entre {
                filas.append(fila + [String(celda)])
                (fila, celda) = ([], .init())
            } else {
                // Nothing in a cell breaks its row.
                celda.append([.control, .lineSeparator, .paragraphSeparator].contains(x.properties.generalCategory) ? " " : x)
            }
        }
        guard !entre || cortado else { return nil }
        if !fila.isEmpty || !celda.isEmpty { filas.append(fila + [String(celda)]) }
        return filas
    }
}
