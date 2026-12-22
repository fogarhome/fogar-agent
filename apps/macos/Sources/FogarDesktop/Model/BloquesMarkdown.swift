import Foundation

/// A block of a reply's Markdown. Its texts keep their inline marks: `RespuestaMarkdown.texto`
/// reads those when they are drawn.
nonisolated indirect enum Bloque: Equatable, Sendable {
    /// Text lines, the blank ones between them included: paragraphs in a row are selected as one.
    case parrafo(String)
    case titulo(nivel: Int, String)
    case lista([Elemento])
    case cita([Bloque])
    case codigo(lenguaje: String?, String)
    /// Every row has as many cells as the header.
    case tabla(cabecera: [String], alineacion: [Alineacion], filas: [[String]])
    case regla

    nonisolated struct Elemento: Equatable, Sendable {
        /// 0 at the edge, 3 at most.
        var nivel: Int
        /// «•» or its number, «3.».
        var marca: String
        var texto: String
    }

    nonisolated enum Alineacion: Equatable, Sendable { case inicio, centro, fin }
}

/// The blocks of a reply, as the gateway's dashboard reads them (`web/src/lib/markdown.ts`), plus
/// nested lists and a code block's language. What does not fit stays as text; no HTML, no images.
///
/// A model that may be under prompt injection writes it, and it is read again with every token:
/// one pass, no regular expressions, and the limits below.
nonisolated enum BloquesMarkdown {
    static let lineaMax = 2000
    static let citaMax = 3
    static let columnasMax = 64
    static let celdasMax = 2000
    static let bloquesMax = 500
    static let elementosMax = 1000

    /// A block and where it is in the reply (its last line break included).
    struct Tramo { let bloque: Bloque; let rango: Range<String.Index> }

    static func leer(_ s: String) -> [Bloque] { tramos(s).map(\.bloque) }

    static func tramos(_ s: String, hondura: Int = 0) -> [Tramo] {
        let lineas = s.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }
        var salida: [Tramo] = []
        /// The first of the text lines still without a block.
        var texto: Int?
        /// The indentations open in the last list, outermost first.
        var sangrias: [Int] = []
        var elementos = 0
        var i = 0

        func rango(_ a: Int, _ b: Int) -> Range<String.Index> {
            lineas[a].startIndex..<(b < lineas.count ? lineas[b].startIndex : s.endIndex)
        }
        func soltarTexto() {
            guard let a = texto else { return }
            texto = nil
            var b = i
            while b > a, vacia(lineas[b - 1]) { b -= 1 }
            salida.append(Tramo(bloque: .parrafo(lineas[a..<b].joined(separator: "\n")), rango: rango(a, i)))
        }
        func bloque(_ b: Bloque, hasta fin: Int) {
            soltarTexto()
            salida.append(Tramo(bloque: b, rango: rango(i, fin)))
            i = fin
        }

        while i < lineas.count {
            let l = lineas[i]
            if vacia(l) {
                i += 1
            } else if salida.count >= bloquesMax || l.utf8.count > lineaMax {
                texto = texto ?? i
                i += 1
            } else if let v = valla(l) {
                var fin = i + 1
                while fin < lineas.count, !cierra(lineas[fin], v) { fin += 1 }
                // The fence's own indentation (inside a list item) is not the code's.
                let cuerpo = lineas[(i + 1)..<fin].map { $0.dropFirst(min(v.sangria, sangria($0).count)) }
                // Unclosed: the reply is still being written.
                bloque(.codigo(lenguaje: v.lenguaje, cuerpo.joined(separator: "\n")), hasta: min(fin + 1, lineas.count))
            } else if let t = RespuestaMarkdown.encabezado(l) {
                bloque(.titulo(nivel: t.nivel, String(sinCierre(t.texto))), hasta: i + 1)
            } else if esRegla(l) {
                bloque(.regla, hasta: i + 1)
            } else if hondura < citaMax, citada(l) != nil {
                var dentro: [Substring] = []
                var fin = i
                while fin < lineas.count, let c = citada(lineas[fin]) { dentro.append(c); fin += 1 }
                bloque(.cita(tramos(dentro.joined(separator: "\n"), hondura: hondura + 1).map(\.bloque)), hasta: fin)
            } else if let (t, fin) = tabla(lineas, i) {
                bloque(t, hasta: fin)
            } else if elementos < elementosMax, let e = elemento(l) {
                elementos += 1
                soltarTexto()
                var items: [Bloque.Elemento] = []
                var desde = lineas[i].startIndex
                if case .lista(let antes)? = salida.last?.bloque {
                    items = antes
                    desde = salida.removeLast().rango.lowerBound
                } else { sangrias = [] }
                while let u = sangrias.last, e.sangria < u { sangrias.removeLast() }
                // One more space is a slip, not a level.
                if e.sangria > (sangrias.last ?? -2) + 1 { sangrias.append(e.sangria) }
                items.append(.init(nivel: min(max(sangrias.count - 1, 0), 3), marca: e.marca, texto: String(e.texto)))
                i += 1
                // Its text goes on in the indented lines right below.
                while i < lineas.count, ancho(lineas[i]) > e.sangria, seguida(lineas[i]), tabla(lineas, i) == nil {
                    items[items.count - 1].texto += "\n" + lineas[i].drop(while: esBlanco)
                    i += 1
                }
                salida.append(Tramo(bloque: .lista(items), rango: desde..<(i < lineas.count ? lineas[i].startIndex : s.endIndex)))
            } else {
                texto = texto ?? i
                i += 1
            }
        }
        soltarTexto()
        return salida
    }

    // MARK: One line

    private static func esBlanco(_ c: Character) -> Bool { c == " " || c == "\t" }
    private static func vacia(_ l: Substring) -> Bool { l.allSatisfy(\.isWhitespace) }
    private static func sangria(_ l: Substring) -> Substring { l.prefix(while: esBlanco) }

    /// How far in it starts: a tab counts as four.
    private static func ancho(_ l: Substring) -> Int { sangria(l).reduce(0) { $0 + ($1 == "\t" ? 4 : 1) } }

    /// Plain text: not the start of another block.
    private static func seguida(_ l: Substring) -> Bool {
        !vacia(l) && l.utf8.count <= lineaMax && valla(l) == nil && elemento(l) == nil && !esRegla(l)
            && citada(l) == nil && RespuestaMarkdown.encabezado(l) == nil
    }

    private struct Valla { let signo: Character; let largo: Int; let sangria: Int; let lenguaje: String? }

    /// Three or more ` or ~, and the language's name.
    private static func valla(_ l: Substring) -> Valla? {
        let s = sangria(l)
        let r = l[s.endIndex...]
        guard let c = r.first, c == "`" || c == "~" else { return nil }
        let marcas = r.prefix { $0 == c }
        let resto = r[marcas.endIndex...].trimmingCharacters(in: .whitespaces)
        // ```x``` in one line is inline code.
        guard marcas.count >= 3, c == "~" || !resto.contains("`") else { return nil }
        let nombre = resto.prefix { !$0.isWhitespace }
        return Valla(signo: c, largo: marcas.count, sangria: s.count,
                     lenguaje: nombre.isEmpty || nombre.count > 20 ? nil : String(nombre))
    }

    private static func cierra(_ l: Substring, _ v: Valla) -> Bool {
        let t = l.trimmingCharacters(in: .whitespaces)
        return t.count >= v.largo && t.allSatisfy { $0 == v.signo }
    }

    /// «## Hecho ##»: without the closing marks, but «C#» keeps its own.
    private static func sinCierre(_ t: Substring) -> Substring {
        func recorta(_ s: Substring) -> Substring { s.lastIndex { !$0.isWhitespace }.map { s[...$0] } ?? "" }
        let s = recorta(t)
        guard let u = s.lastIndex(where: { $0 != "#" }) else { return "" }
        return s[u].isWhitespace ? recorta(s[...u]) : s
    }

    /// `---`, `***`, `_ _ _`.
    private static func esRegla(_ l: Substring) -> Bool {
        guard let c = l.first(where: { !esBlanco($0) }), "-*_".contains(c) else { return false }
        var n = 0
        for x in l where !x.isWhitespace {
            guard x == c else { return false }
            n += 1
        }
        return n >= 3
    }

    private static func citada(_ l: Substring) -> Substring? {
        let r = l.drop(while: esBlanco)
        guard r.first == ">" else { return nil }
        let t = r.dropFirst()
        return t.first == " " ? t.dropFirst() : t
    }

    private static func elemento(_ l: Substring) -> (sangria: Int, marca: String, texto: Substring)? {
        let s = sangria(l)
        let r = l[s.endIndex...]
        let ancho = ancho(l)
        if let c = r.first, "-*+".contains(c), let d = r.dropFirst().first, esBlanco(d) {
            return (ancho, "•", r.dropFirst(2).drop(while: esBlanco))
        }
        let n = r.prefix { $0.isASCII && $0.isNumber }
        let t = r[n.endIndex...]
        guard (1...9).contains(n.count), t.first == "." || t.first == ")", let d = t.dropFirst().first, esBlanco(d) else { return nil }
        return (ancho, "\(n).", t.dropFirst(2).drop(while: esBlanco))
    }

    // MARK: Tables

    private static func tabla(_ lineas: [Substring], _ i: Int) -> (Bloque, Int)? {
        guard i + 1 < lineas.count, lineas[i].contains("|"), lineas[i + 1].utf8.count <= lineaMax, lineas[i + 1].contains("-") else { return nil }
        let cabecera = celdas(lineas[i])
        let alineacion = celdas(lineas[i + 1]).map(alineacion)
        guard cabecera.count == alineacion.count, cabecera.count <= columnasMax, !alineacion.contains(nil) else { return nil }
        var filas: [[String]] = []
        var fin = i + 2
        while fin < lineas.count, lineas[fin].contains("|"), seguida(lineas[fin]),
              (filas.count + 1) * cabecera.count <= celdasMax {
            let c = celdas(lineas[fin]).prefix(cabecera.count)
            filas.append(c + Array(repeating: "", count: cabecera.count - c.count))
            fin += 1
        }
        return (.tabla(cabecera: cabecera, alineacion: alineacion.compactMap(\.self), filas: filas), fin)
    }

    /// `---`, `:--`, `:-:`, `--:`; `nil`: not a separator.
    private static func alineacion(_ c: String) -> Bloque.Alineacion? {
        let guiones = c.drop { $0 == ":" }.prefix { $0 == "-" }
        let (a, b) = (c.hasPrefix(":"), c.hasSuffix(":"))
        guard !guiones.isEmpty, guiones.count + (a ? 1 : 0) + (b ? 1 : 0) == c.count else { return nil }
        return b ? (a ? .centro : .fin) : .inicio
    }

    /// The cells between bars; `\|` is a bar of the text.
    private static func celdas(_ l: Substring) -> [String] {
        var salida = [""]
        var escapada = false
        let t = l.trimmingCharacters(in: .whitespaces)
        for c in t.hasPrefix("|") ? t.dropFirst() : t[...] {
            if c == "|", !escapada { salida.append("") } else {
                if c == "|" { salida[salida.count - 1].removeLast() }
                salida[salida.count - 1].append(c)
            }
            escapada = c == "\\" && !escapada
        }
        if salida.count > 1, salida.last == "" { salida.removeLast() }
        return salida.map { $0.trimmingCharacters(in: .whitespaces) }
    }
}
