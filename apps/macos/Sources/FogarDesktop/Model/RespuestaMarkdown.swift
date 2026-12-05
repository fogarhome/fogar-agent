import Foundation

/// A reply's Markdown as the conversation shows it, with no dependency: Foundation's parser for the
/// inline marks (bold, italic, code, links), line by line so line breaks stay; headings in bold,
/// list items with «•» and fenced code in monospace, so a reply reads well without a Markdown
/// engine. Never breaks the view: a line that does not parse stays plain text. Only http(s) links
/// stay links (anything else keeps its text and loses the link).
enum RespuestaMarkdown {
    /// The last replies read, so a render asking two or three times (text, VoiceOver, the listen
    /// hint, the announcement) parses once per token. Bounded: emptied when full.
    private static var leidas: [String: AttributedString] = [:]
    static let leidasMax = 32

    static func texto(_ s: String) -> AttributedString {
        if let a = leidas[s] { return a }
        let a = leer(s)
        if leidas.count >= leidasMax { leidas.removeAll(keepingCapacity: true) }
        leidas[s] = a
        return a
    }

    private static func leer(_ s: String) -> AttributedString {
        var lineas: [AttributedString] = []
        var enCodigo = false
        for linea in s.split(separator: "\n", omittingEmptySubsequences: false) {
            if linea.drop(while: { $0 == " " }).hasPrefix("```") {
                enCodigo.toggle() // the fence itself is not shown
                continue
            }
            if enCodigo {
                var c = AttributedString(String(linea))
                c.inlinePresentationIntent = .code
                lineas.append(c)
            } else if let titulo = encabezado(linea) {
                lineas.append(negrita(enLinea(String(titulo))))
            } else if let v = vineta(linea) {
                lineas.append(AttributedString(v.sangria + "• ") + enLinea(String(v.resto)))
            } else {
                lineas.append(enLinea(String(linea)))
            }
        }
        var salida = AttributedString()
        for (n, l) in lineas.enumerated() {
            if n > 0 { salida += AttributedString("\n") }
            salida += l
        }
        return salida
    }

    /// The reply as plain text (VoiceOver, announcements): what the person sees, without the marks.
    static func plano(_ s: String) -> String { String(texto(s).characters) }

    /// One line's inline marks. Plain text if the parser gives up.
    static func enLinea(_ s: String) -> AttributedString {
        let opciones = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false,
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible)
        guard var a = try? AttributedString(markdown: s, options: opciones) else { return AttributedString(s) }
        let ajenos = a.runs.filter { r in r.link.map { !esWeb($0) } ?? false }.map(\.range)
        for r in ajenos { a[r].link = nil }
        // A link whose text looks like another address shows where it really goes (Sito,
        // 2026-12-05): «[https://banco](https://otra)» reads «https://otra». From the end, so the
        // earlier ranges stay valid.
        let enganosos = a.runs[\.link].compactMap { link, r -> (Range<AttributedString.Index>, URL)? in
            guard let link, enganoso(String(a[r].characters), destino: link) else { return nil }
            return (r, link)
        }
        for (r, link) in enganosos.reversed() {
            let atributos = a[r].runs.first?.attributes ?? AttributeContainer()
            a.replaceSubrange(r, with: AttributedString(link.absoluteString, attributes: atributos))
        }
        return a
    }

    /// The link's text names an address (`https://…`, `www.…` or `algo.es/…`) on another host than
    /// where it goes.
    static func enganoso(_ texto: String, destino: URL) -> Bool {
        let t = texto.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, !t.contains(" "), let real = anfitrion(destino) else { return false }
        let dicho = URL(string: t).flatMap(anfitrion)
            ?? (t.contains(".") ? URL(string: "https://" + t).flatMap(anfitrion) : nil)
        guard let dicho, dicho.contains(".") else { return false }
        return dicho != real
    }

    /// The host without `www.`, lowercased.
    static func anfitrion(_ u: URL) -> String? {
        guard var h = u.host?.lowercased(), !h.isEmpty else { return nil }
        if h.hasPrefix("www.") { h.removeFirst(4) }
        return h
    }

    static func esWeb(_ url: URL) -> Bool {
        guard let s = url.scheme?.lowercased() else { return false }
        return s == "http" || s == "https"
    }

    /// `# Título` … `###### Título` (up to three spaces before): the title.
    static func encabezado(_ l: Substring) -> Substring? {
        let sangria = l.prefix(while: { $0 == " " })
        guard sangria.count <= 3 else { return nil }
        let resto = l.dropFirst(sangria.count)
        let marcas = resto.prefix(while: { $0 == "#" })
        guard (1...6).contains(marcas.count), resto.dropFirst(marcas.count).first == " " else { return nil }
        return resto.dropFirst(marcas.count).drop(while: { $0 == " " })
    }

    /// `- uno`, `* uno`, `+ uno` (any indentation, kept): the indentation and the item.
    static func vineta(_ l: Substring) -> (sangria: String, resto: Substring)? {
        let sangria = l.prefix(while: { $0 == " " || $0 == "\t" })
        let resto = l.dropFirst(sangria.count)
        guard let c = resto.first, c == "-" || c == "*" || c == "+", resto.dropFirst().first == " " else { return nil }
        return (String(sangria), resto.dropFirst(2))
    }

    static func negrita(_ a: AttributedString) -> AttributedString {
        var b = a
        for r in a.runs {
            b[r.range].inlinePresentationIntent = (r.inlinePresentationIntent ?? []).union(.stronglyEmphasized)
        }
        return b
    }
}
