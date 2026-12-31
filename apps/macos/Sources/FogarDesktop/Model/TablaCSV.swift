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
        // A row of one cell, as a title, has nothing to line up.
        for f in largos where f.count > 1 {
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

    /// The one that cuts more of the first rows into the same number of cells: a title over them has
    /// its own commas, and so have decimals. Nil: there is only one column.
    private static func separador(_ s: String) -> Unicode.Scalar? {
        // It is read three times: with very wide rows, by fewer than ten.
        let s = String(s.unicodeScalars.prefix(1 << 16))
        var gana: Unicode.Scalar?, mas = 0
        // The comma last: level, it is a decimal's.
        for sep: Unicode.Scalar in [";", "\t", ","] {
            // Cut, for this: a quote never closed is told once it is chosen.
            let leidas = (filas(s, sep, cortado: true, tope: 10) ?? []).filter { $0 != [""] }
            // Any sentence may have a comma: a few in a single column are not two.
            if sep == ",", leidas.count(where: { $0.count > 1 }) * 2 < leidas.count { continue }
            let partidas = leidas.filter {
                // «4,2»: a decimal, and maybe the only column.
                $0.count > 1 && !(sep == "," && $0.count == 2 && $0[0].last?.isNumber == true && $0[1].first?.isNumber == true)
            }
            let veces = Dictionary(partidas.map { ($0.count, 1) }, uniquingKeysWith: +).values.max() ?? 0
            if veces > mas { (gana, mas) = (sep, veces) }
        }
        return gana
    }

    /// Nil: some quotes are never closed. In a file that is cut, the cut closes them. No more than
    /// `tope` that are not empty.
    private static func filas(_ s: String, _ sep: Unicode.Scalar, cortado: Bool, tope: Int = .max) -> [[String]]? {
        var filas: [[String]] = [], fila: [String] = [], celda = String.UnicodeScalarView(), entre = false
        var blanca = true, llenas = 0 // only spaces in the cell so far
        var it = s.unicodeScalars.makeIterator(), sigue = it.next()
        while let x = sigue {
            sigue = it.next()
            if x == "\r", sigue == "\n" { continue }
            if x == "\"", entre, sigue == "\"" {
                celda.append(x)
                sigue = it.next()
            } else if x == "\"", entre || blanca {
                if !entre, !celda.isEmpty { celda = .init() }
                entre.toggle()
                blanca = celda.isEmpty
            } else if x == sep, !entre {
                fila.append(String(celda))
                (celda, blanca) = (.init(), true)
            } else if x == "\n" || x == "\r", !entre {
                if !fila.isEmpty || !celda.isEmpty { llenas += 1 }
                filas.append(fila + [String(celda)])
                (fila, celda, blanca) = ([], .init(), true)
                if llenas == tope { return filas }
            } else {
                if x != " " { blanca = false }
                // Nothing in a cell breaks its row.
                celda.append([.control, .lineSeparator, .paragraphSeparator].contains(x.properties.generalCategory) ? " " : x)
            }
        }
        guard !entre || cortado else { return nil }
        if !fila.isEmpty || !celda.isEmpty { filas.append(fila + [String(celda)]) }
        return filas
    }
}
