import Foundation

/// A reply's Markdown as the conversation shows it, with no dependency: Foundation's parser for the
/// inline marks (bold, italic, code, links), line by line so line breaks stay; headings in bold,
/// list items with «•» and fenced code in monospace, so a reply reads well without a Markdown
/// engine. Never breaks the view: a line that does not parse stays plain text. Only http(s) links
/// stay links (anything else keeps its text and loses the link).
///
/// Links as the gateway's dashboard shows them (`web/src/components/MarkdownTexto.ts`): a link with
/// its own words gets its host after it, so where it leads shows; with `tarjetas` (a finished reply:
/// mid-stream a URL may be cut), a GitHub PR, issue or repo becomes a badge, `repo#n`, read from the
/// URL alone, with no request. The view draws both from the `Pieza` attribute.
enum RespuestaMarkdown {
    /// The last replies read, so a render asking two or three times (text, VoiceOver, the listen
    /// hint, the announcement) parses once per token. Bounded: emptied when full.
    private static var leidas: [String: AttributedString] = [:]
    static let leidasMax = 32

    static func texto(_ s: String, tarjetas: Bool = false) -> AttributedString {
        let clave = (tarjetas ? "1" : "0") + s
        if let a = leidas[clave] { return a }
        let a = leer(s, tarjetas: tarjetas)
        if leidas.count >= leidasMax { leidas.removeAll(keepingCapacity: true) }
        leidas[clave] = a
        return a
    }

    private static func leer(_ s: String, tarjetas: Bool) -> AttributedString {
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
                lineas.append(negrita(enLinea(String(titulo), tarjetas: tarjetas)))
            } else if let v = vineta(linea) {
                lineas.append(AttributedString(v.sangria + "• ") + enLinea(String(v.resto), tarjetas: tarjetas))
            } else {
                lineas.append(enLinea(String(linea), tarjetas: tarjetas))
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

    /// What VoiceOver reads: the text, with each badge said as what it is («PR fogar-gateway#527»).
    static func hablado(_ a: AttributedString) -> String {
        a.runs.map { r in
            let t = String(a[r.range].characters)
            guard case .github(let g)? = r[Pieza.self] else { return t }
            return g.tipo.nombre + " " + t
        }.joined()
    }

    /// One line's inline marks. Plain text if the parser gives up.
    static func enLinea(_ s: String, tarjetas: Bool = false) -> AttributedString {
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
        // Badges and hosts, from the end too. A bare URL (its text is the address) needs no host.
        let enlaces = a.runs[\.link].compactMap { link, r in link.map { (r, $0) } }
        for (r, link) in enlaces.reversed() {
            let dicho = String(a[r].characters)
            let suelto = dicho == link.absoluteString
            if tarjetas, let g = RefGithub(link.absoluteString) {
                var badge = AttributedString(g.etiqueta, attributes: a[r].runs.first?.attributes ?? AttributeContainer())
                badge[Pieza.self] = .github(g)
                // A bare URL, or words that only say the number («#522»), is just the badge.
                if suelto || dicho.wholeMatch(of: #/\s*#?\d+\s*/#) != nil {
                    a.replaceSubrange(r, with: badge)
                } else {
                    // The space is part of the link: words and badge read as one piece.
                    let espacio = AttributedString(" ", attributes: a[r].runs.first?.attributes ?? AttributeContainer())
                    a.insert(espacio + badge, at: r.upperBound)
                }
            } else if !suelto, let host = link.host?.lowercased(), !nombraAnfitrion(dicho, host) {
                var h = AttributedString(" (\(host))")
                h[Pieza.self] = .anfitrion
                a.insert(h, at: r.upperBound)
            }
        }
        return a
    }

    /// The link's words already name its host (`www.fogar.example` → fogar.example).
    static func nombraAnfitrion(_ texto: String, _ host: String) -> Bool {
        let t = texto.lowercased()
        return t.contains(host) || (host.hasPrefix("www.") && t.contains(host.dropFirst(4)))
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

/// What a run of a reply is drawn as, beyond its text: a link's host, or a GitHub badge.
nonisolated enum Pieza: AttributedStringKey {
    typealias Value = Tipo
    static let name = "fogar.pieza"
    enum Tipo: Hashable, Sendable {
        case anfitrion
        case github(RefGithub)
    }
}

/// A GitHub PR, issue or repo, read from its URL alone. The PR and issue shape is the dashboard's
/// (`web/src/lib/linkPreview.ts`, cases in `githubLinks.json`): matched on the raw string, because
/// `URL` would quietly accept `user@`, `:443` or a look-alike host.
nonisolated struct RefGithub: Hashable, Sendable {
    enum Tipo: Hashable, Sendable {
        case pr, issue, repo
        var nombre: String {
            switch self {
            case .pr: "PR"
            case .issue: "Issue"
            case .repo: "Repositorio"
            }
        }
    }
    let owner: String
    let repo: String
    let tipo: Tipo
    let numero: Int?

    /// The home organisation: its repos are shown without the owner (`fogar-gateway#527`).
    static let casa = "fogarhome"
    /// First path parts that are GitHub's own pages, not an owner (`github.com/settings/tokens`).
    static let reservados: Set<String> = [
        "about", "apps", "collections", "customer-stories", "enterprise", "events", "explore",
        "features", "issues", "login", "marketplace", "new", "notifications", "orgs", "pricing",
        "pulls", "search", "settings", "sponsors", "topics", "trending", "users",
    ]

    private nonisolated(unsafe) static let pr = #/^https://github\.com/([A-Za-z0-9][A-Za-z0-9-]{0,38})/(?!\.{1,2}/)([A-Za-z0-9._-]{1,100})/(pull|issues)/([1-9][0-9]{0,8})(?:/(?:files|commits|checks))?/?(?:[?#]\S*)?$/#
    private nonisolated(unsafe) static let repoSolo = #/^https://github\.com/([A-Za-z0-9][A-Za-z0-9-]{0,38})/(?!\.{1,2}/?(?:[?#]|$))([A-Za-z0-9._-]{1,100})/?(?:[?#]\S*)?$/#

    init?(_ href: String) {
        guard href.count <= 2048 else { return nil }
        if let m = href.wholeMatch(of: Self.pr) {
            (owner, repo, tipo, numero) = (String(m.1), String(m.2), m.3 == "pull" ? .pr : .issue, Int(m.4))
        } else if let m = href.wholeMatch(of: Self.repoSolo), !Self.reservados.contains(m.1.lowercased()) {
            (owner, repo, tipo, numero) = (String(m.1), String(m.2), .repo, nil)
        } else {
            return nil
        }
    }

    /// `repo#n` for the home organisation, `owner/repo#n` for anyone else; a repo without `#n`.
    var etiqueta: String {
        let nombre = owner.lowercased() == Self.casa ? repo : "\(owner)/\(repo)"
        return numero.map { "\(nombre)#\($0)" } ?? nombre
    }
}
