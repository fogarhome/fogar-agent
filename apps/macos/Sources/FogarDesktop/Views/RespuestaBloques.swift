import AppKit
import FogarWire
import SwiftUI

/// A reply's blocks, one under the other (DESIGN.md, Replies).
struct RespuestaBloques: View {
    let bloques: [Bloque]
    /// GitHub links as badges: only in a finished reply.
    var tarjetas = false

    var body: some View {
        let _ = cuerpo("RespuestaBloques")
        VStack(alignment: .leading, spacing: 0) {
            // By position: a reply only grows at its end.
            ForEach(Array(bloques.enumerated()), id: \.offset) { n, b in
                vista(b).padding(.top, n == 0 ? 0 : Self.separacion(bloques[n - 1], b))
            }
        }
    }

    static func separacion(_ antes: Bloque, _ b: Bloque) -> CGFloat {
        if case .titulo = b { return 20 }
        if case .titulo = antes { return 6 }
        return max(margen(antes), margen(b))
    }

    private static func margen(_ b: Bloque) -> CGFloat {
        switch b {
        case .parrafo, .titulo, .lista: 10
        case .cita, .codigo, .tabla: 12
        case .regla: 16
        }
    }

    @ViewBuilder private func vista(_ b: Bloque) -> some View {
        switch b {
        case .parrafo(let t):
            prosa(t)
        case let .titulo(nivel, t):
            prosa(t, Tipo.texto(nivel == 1 ? 20 : nivel == 2 ? 18 : 16, peso: nivel < 3 ? 600 : 650))
                .accessibilityAddTraits(.isHeader)
        case .lista(let items):
            let anchos = Self.anchos(items)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, e in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        // Numbers end on the same edge, whatever their digits.
                        Text(e.marca).monospacedDigit().font(Tipo.texto(16)).foregroundStyle(Color.huesoSuave)
                            .fixedSize().frame(minWidth: anchos[e.nivel], alignment: .trailing)
                        prosa(e.texto)
                    }
                    .padding(.leading, CGFloat(e.nivel) * 22)
                    .accessibilityElement(children: .combine)
                }
            }
        case .cita(let dentro):
            RespuestaBloques(bloques: dentro, tarjetas: tarjetas)
                .foregroundStyle(Color.huesoSuave)
                .padding(.leading, 14)
                .overlay(alignment: .leading) { Rectangle().fill(Color.bordeControl).frame(width: 2) }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Cita")
        case let .codigo(lenguaje, codigo):
            BloqueCodigo(lenguaje: lenguaje, codigo: codigo)
        case let .tabla(cabecera, alineacion, filas):
            BloqueTabla(cabecera: cabecera, alineacion: alineacion, filas: filas, tarjetas: tarjetas)
        case .regla:
            Rectangle().fill(Color.veta).frame(height: 1).accessibilityHidden(true)
        }
    }

    private func prosa(_ t: String, _ fuente: Font = Tipo.texto(16)) -> some View {
        ProsaBloque(markdown: t, tarjetas: tarjetas)
            .font(fuente).lineSpacing(6)
            .textSelection(.enabled)
    }

    /// A text block as it is drawn and as VoiceOver reads it, from one build: the label is said
    /// from the same `AttributedString` the view shows.
    static func pintado(_ t: String, tarjetas: Bool) -> (md: AttributedString, hablado: String) {
        let md = RespuestaMarkdown.texto(t, tarjetas: tarjetas)
        return (md, RespuestaMarkdown.hablado(md))
    }

    /// The marks' width at each level: 14 pt fit «•» and «9.»; each digit more needs its own 9.
    private static func anchos(_ items: [Bloque.Elemento]) -> [CGFloat] {
        items.reduce(into: [14, 14, 14, 14]) { $0[$1.nivel] = max($0[$1.nivel], 14 + 9 * CGFloat($1.marca.count - 2)) }
    }
}

/// A text block, built from its Markdown here and not in `RespuestaBloques.body`: while a reply
/// grows, SwiftUI compares this view's `String` and skips the blocks that did not change, instead
/// of comparing a freshly built `AttributedString` with the last one. The label goes on the same
/// `Text` as before; the font, spacing and selection reach it through the environment.
private struct ProsaBloque: View {
    let markdown: String
    let tarjetas: Bool

    var body: some View {
        let _ = cuerpo("ProsaBloque")
        let p = RespuestaBloques.pintado(markdown, tarjetas: tarjetas)
        return RespuestaTexto(md: p.md, tarjetas: tarjetas)
            .accessibilityLabel(p.hablado)
    }
}

/// Code: its language and the copy button over it, and long lines scroll sideways instead of breaking.
private struct BloqueCodigo: View {
    let lenguaje: String?
    let codigo: String

    var body: some View {
        let _ = cuerpo("BloqueCodigo")
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(lenguaje ?? "Código").font(Tipo.texto(12, peso: 550)).foregroundStyle(Color.huesoTenue)
                Spacer(minLength: 8)
                BotonCopiar(texto: codigo, que: "el código")
            }
            .padding(.leading, 14).padding(.trailing, 6).padding(.vertical, 5)
            Rectangle().fill(Color.veta).frame(height: 1)
            Desplazable {
                Text(codigo).font(.system(size: 13, design: .monospaced)).lineSpacing(4).foregroundStyle(Color.hueso)
                    .textSelection(.enabled)
                    .fixedSize()
                    .padding(14)
            }
        }
        .modifier(Marco())
    }
}

private struct BloqueTabla: View {
    let cabecera: [String]
    let alineacion: [Bloque.Alineacion]
    let filas: [[String]]
    let tarjetas: Bool
    @Environment(\.openURL) private var openURL

    var body: some View {
        let _ = cuerpo("BloqueTabla")
        Desplazable {
            Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                fila(cabecera, peso: 600)
                ForEach(Array(filas.enumerated()), id: \.offset) { _, f in
                    Rectangle().fill(Color.veta).frame(height: 1).gridCellUnsizedAxes(.horizontal)
                    fila(f, peso: 400)
                }
            }
        }
        .modifier(Marco())
        // VoiceOver goes row by row, each value after its column's name.
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Tabla: \(cabecera.map { RespuestaMarkdown.plano($0) }.joined(separator: ", "))")
        .accessibilityChildren {
            ForEach(Array(filas.enumerated()), id: \.offset) { _, f in
                Text(RespuestaMarkdown.fila(f, cabecera)).accessibilityActions {
                    ForEach(Array(f.flatMap { RespuestaMarkdown.texto($0).runs.compactMap(\.link) }.enumerated()), id: \.offset) { _, url in
                        Button("Abrir \(url.host() ?? url.absoluteString)") { openURL(url) }
                    }
                }
            }
        }
    }

    private func fila(_ celdas: [String], peso: CGFloat) -> some View {
        GridRow {
            ForEach(Array(zip(celdas, alineacion).enumerated()), id: \.offset) { _, c in
                AnchoMaximo(260) {
                    RespuestaTexto(md: RespuestaMarkdown.texto(c.0, tarjetas: tarjetas), tarjetas: tarjetas)
                        .font(Tipo.texto(14, peso: peso)).foregroundStyle(Color.hueso).lineSpacing(3)
                        .multilineTextAlignment(c.1 == .inicio ? .leading : c.1 == .centro ? .center : .trailing)
                        .textSelection(.enabled)
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .gridColumnAlignment(c.1 == .inicio ? .leading : c.1 == .centro ? .center : .trailing)
            }
        }
    }
}

/// Its content as wide as it wants up to `ancho`, then on more lines. `frame(maxWidth:)` does not
/// do it inside a sideways scroll: with no width offered, the text would stay on one line, cut.
private struct AnchoMaximo: Layout {
    let ancho: CGFloat
    init(_ ancho: CGFloat) { self.ancho = ancho }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(ProposedViewSize(width: ancho, height: nil)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: ancho, height: nil))
    }
}

/// Scrolls sideways only when it does not fit: a scroll view that has nothing to scroll would still
/// be in the way of the thread's own.
private struct Desplazable<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        let _ = cuerpo("Desplazable")
        ViewThatFits(in: .horizontal) {
            content
            ScrollView(.horizontal) { content }
        }
    }
}

private struct Marco: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(Color.piedra)
            .clipShape(RoundedRectangle(cornerRadius: Medida.radioNodo))
            .overlay(RoundedRectangle(cornerRadius: Medida.radioNodo).strokeBorder(Color.veta, lineWidth: 1))
    }
}

/// A command to run on another computer, whole and ready to copy.
struct OrdenCopiable: View {
    let texto: String
    var que = "la orden"

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text(verbatim: texto).font(.system(size: 12, design: .monospaced)).foregroundStyle(Color.hueso)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.noche))
            BotonCopiar(texto: texto, que: que)
        }
    }
}

/// The two squares, a tick for a moment once copied. Its name is in the tooltip.
struct BotonCopiar: View {
    let texto: String
    /// What it copies, for the tooltip and VoiceOver: «el código».
    let que: String
    @State private var copiado = 0

    var body: some View {
        let _ = cuerpo("BotonCopiar")
        Button("Copiar \(que)", systemImage: copiado > 0 ? "checkmark" : "square.on.square") {
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(texto, forType: .string) else { return }
            copiado += 1
            AccessibilityNotification.Announcement("Copiado").post()
        }
        .buttonStyle(BotonIcono())
        .help(copiado > 0 ? "Copiado" : "Copiar \(que)")
        .task(id: copiado) {
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copiado = 0 }
        }
    }
}

/// A reply's text with its pieces drawn: a link's host quiet after it, a GitHub badge as its glyph
/// and `repo#n` in the link's place. Still one `Text`, so it wraps, selects and reads as prose.
struct RespuestaTexto: View {
    let md: AttributedString
    /// `md` was built with GitHub badges: the reply is finished.
    let tarjetas: Bool
    @Environment(Conversacion.self) private var conv

    /// The GitHub links of a reply, to ask for their state.
    static func refs(_ md: AttributedString) -> [RefGithub] {
        md.runs[Pieza.self].compactMap { p, _ in if case .github(let g)? = p { g } else { nil } }
    }

    /// What the badges' task is keyed on: nothing while the reply is written (built without
    /// badges, `md` has no refs and asking would do nothing), so the task is not restarted on
    /// every token; the text once it is finished.
    static func peticion(_ md: AttributedString, tarjetas: Bool) -> AttributedString? {
        tarjetas ? md : nil
    }

    var body: some View {
        let _ = cuerpo("RespuestaTexto")
        let estados = conv.github.estados
        let peticion = Self.peticion(md, tarjetas: tarjetas)
        return md.runs[Pieza.self].reduce(Text("")) { t, par in
            let (pieza, r) = par
            let trozo = AttributedString(md[r])
            switch pieza {
            case nil:
                return Text("\(t)\(Text(Self.vestido(trozo)))")
            case .anfitrion:
                return Text("\(t)\(Text(trozo).font(Tipo.texto(13)).foregroundStyle(Color.huesoTenue))")
            case .github(let g):
                // A link like any other (blue, underlined). A pull request's glyph takes GitHub's
                // colour for its state once the gateway says it (Sito, 2026-12-22: an exception to
                // the status-marks), and the state follows in words: colour is never alone.
                // Kept on one line: no break after the glyph or at a hyphen.
                var nombre = AttributedString(String(trozo.characters).replacingOccurrences(of: "-", with: "\u{2011}"),
                                              attributes: trozo.runs.first?.attributes ?? AttributeContainer())
                nombre = Self.vestido(nombre)
                let estado = estados[g]
                let glifo = Text(Image(systemName: Self.glifo(g.tipo, estado)))
                    .foregroundStyle(estado.map(Color.github) ?? Color.enlace)
                let insignia = Text("\(t)\(glifo)\u{202F}\(Text(nombre).fontWeight(.medium).monospacedDigit())")
                guard let estado else { return insignia }
                return Text("\(insignia)\(Text(" " + Textos.github(estado)).font(Tipo.texto(13)).foregroundStyle(Color.huesoTenue))")
            }
        }
        // Badges exist only once the reply is finished: only whole URLs are asked about.
        .task(id: peticion) {
            guard tarjetas else { return }
            conv.github.pedir(Self.refs(md), en: conv.vista?.id)
        }
    }

    /// Inline code on a veil. A link looks like one: the link colour and an underline (it is under 3:1 against the text
    /// around it, so colour alone fails WCAG 1.4.1; AppKit draws links the same way).
    static func vestido(_ a: AttributedString) -> AttributedString {
        var a = a
        for r in a.runs where r.link != nil {
            a[r.range].foregroundColor = Color.enlace
            a[r.range].underlineStyle = .single
        }
        for r in a.runs where r.inlinePresentationIntent?.contains(.code) == true { a[r.range].backgroundColor = Color.velo }
        return a
    }

    static func glifo(_ t: RefGithub.Tipo, _ estado: WireGithubState? = nil) -> String {
        switch t {
        case .pr: estado == .merged ? "arrow.triangle.merge" : "arrow.triangle.pull"
        case .issue: "smallcircle.filled.circle"
        case .repo: "book.closed"
        }
    }
}
