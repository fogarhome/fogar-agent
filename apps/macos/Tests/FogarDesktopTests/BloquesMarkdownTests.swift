import FogarWire
import Foundation
import Testing
@testable import FogarDesktop

/// A reply's blocks: the gateway's cases (`web/src/lib/markdown.test.ts`) and what only the Mac reads.
@Suite struct BloquesMarkdownTests {
    private func leer(_ s: String) -> [Bloque] { BloquesMarkdown.leer(s) }
    private func e(_ nivel: Int, _ marca: String, _ texto: String) -> Bloque.Elemento { .init(nivel: nivel, marca: marca, texto: texto) }

    @Test func parrafosYListas() {
        #expect(leer("uno\ndos\n\ntres\n\n- a\n- b\n\n1. c\n2) d\nfin") == [
            .parrafo("uno\ndos\n\ntres"), .lista([e(0, "•", "a"), e(0, "•", "b"), e(0, "1.", "c"), e(0, "2.", "d")]), .parrafo("fin"),
        ])
        #expect(leer("**a** b\n-c\n3.5 kg") == [.parrafo("**a** b\n-c\n3.5 kg")])
        #expect(leer("") == [] && leer("\n \n") == [])
    }

    @Test func listasAnidadas() {
        #expect(leer("1. a\n   - b\n      - c\n   - d\n2. f\n g\n\n   sigue") == [
            .lista([e(0, "1.", "a"), e(1, "•", "b"), e(2, "•", "c"), e(1, "•", "d"), e(0, "2.", "f\ng")]), .parrafo("   sigue"),
        ])
        #expect(leer((0..<9).map { String(repeating: "  ", count: $0) + "- x" }.joined(separator: "\n"))
            == [.lista([0, 1, 2, 3, 3, 3, 3, 3, 3].map { e($0, "•", "x") })])
    }

    /// Every item is a row of the view.
    @Test func lasListasTienenTope() {
        let b = leer(String(repeating: "- a\n", count: 3000))
        guard case .lista(let items)? = b.first else { Issue.record("\(b.count)"); return }
        #expect(items.count == BloquesMarkdown.elementosMax && b.count == 2, "the rest stays as text")
        #expect(leer("\t- a\n\t\tsigue") == [.lista([e(0, "•", "a\nsigue")])])
    }

    @Test func codigo() {
        #expect(leer("1. a\n   ```bash\n   ls\n     -l\n   ```\n2. b") == [
            .lista([e(0, "1.", "a")]), .codigo(lenguaje: "bash", "ls\n  -l"), .lista([e(0, "2.", "b")]),
        ])
        #expect(leer("```\na\n```python\nb\n```\nfin") == [.codigo(lenguaje: nil, "a\n```python\nb"), .parrafo("fin")])
        #expect(leer("a\n~~~\nx\n```\ny") == [.parrafo("a"), .codigo(lenguaje: nil, "x\n```\ny")], "still being written")
        #expect(leer("```x``` y") == [.parrafo("```x``` y")])
    }

    @Test func titulosReglasYCitas() {
        #expect(leer("## Resumen ##\ntexto\n\n---\n> citado\n> **sigue**\n>\n> - a\nfin") == [
            .titulo(nivel: 2, "Resumen"), .parrafo("texto"), .regla,
            .cita([.parrafo("citado\n**sigue**"), .lista([e(0, "•", "a")])]), .parrafo("fin"),
        ])
        #expect(leer("# C#\n#hashtag") == [.titulo(nivel: 1, "C#"), .parrafo("#hashtag")])
        #expect(leer("* * *\n- - -") == [.regla, .regla])
        var b = leer(String(repeating: ">", count: 1000) + " x").first
        var hondura = 0
        while case .cita(let dentro)? = b { hondura += 1; b = dentro.first }
        #expect(hondura == 3)
    }

    @Test func tablas() {
        #expect(leer("| PR | Estado | n |\n|---|:---:|--:|\n| #1 | `a \\| b` | 1 |\n| #2 |\n| #3 | a | b | c |\n\nfin") == [
            .tabla(cabecera: ["PR", "Estado", "n"], alineacion: [.inicio, .centro, .fin],
                   filas: [["#1", "`a | b`", "1"], ["#2", "", ""], ["#3", "a", "b"]]),
            .parrafo("fin"),
        ])
        #expect(leer("a | b\n--|--\n1 | 2") == [.tabla(cabecera: ["a", "b"], alineacion: [.inicio, .inicio], filas: [["1", "2"]])])
        #expect(leer("1. a\n   | x | y |\n   |--|--|\n   | 1 | 2 |\n- usa p|q") == [
            .lista([e(0, "1.", "a")]), .tabla(cabecera: ["x", "y"], alineacion: [.inicio, .inicio], filas: [["1", "2"]]), .lista([e(0, "•", "usa p|q")]),
        ])
        #expect(leer("a | b\nc | d") == [.parrafo("a | b\nc | d")])
        #expect(leer("a | b\n---") == [.parrafo("a | b"), .regla])
        #expect(RespuestaMarkdown.plano("| PR | Estado |\n|--|--|\n| **1** | |\n| 2 | ok |") == "PR: 1\nPR: 2, Estado: ok")
    }

    /// Nothing but blank lines is left out of the blocks, and they come in order.
    @Test func losTramosCubrenLaRespuesta() {
        let s = "hola\n\n## t\n- a\n  b\n\n- c\n| a | b |\n|--|--|\n| 1 | 2 |\n> q\n```\nx\n```\nfin"
        let t = BloquesMarkdown.tramos(s)
        #expect(t.map { String(s[$0.rango]) }.joined() == s)
    }

    /// A step inside a table waits for its end.
    @Test func unPasoNoParteUnaTabla() {
        let s = "Mira\n| a | b |\n|--|--|\n| 1 | 2 |\nfin"
        let p = Pasos.piezas(s, [WireStep(step: 1, name: "exec", state: .done, ms: nil, detail: nil, at: 12, io: false)])
        guard p.count == 3, case .texto(let antes) = p[0], case .texto(let despues) = p[2] else { Issue.record("\(p)"); return }
        #expect(antes == "Mira\n| a | b |\n|--|--|\n| 1 | 2 |\n" && despues == "fin")
    }

    /// Hostile input, read again with every token. The limit catches a blow-up, not a slow shared CI Mac (0.41 s there).
    @Test(arguments: [
        "# a" + String(repeating: " ", count: 40_000) + "x", String(repeating: "[", count: 40_000),
        "a | b\n-" + String(repeating: " ", count: 40_000) + "x", String(repeating: "|", count: 1999) + "\n" + String(repeating: "|-", count: 999),
        String(repeating: "- a\n", count: 10_000), String(repeating: "> ", count: 20_000), String(repeating: "```\n", count: 10_000),
        "a|b\n-|-\n" + String(repeating: "1|2\n", count: 10_000), String(repeating: "#" + String(repeating: " ", count: 1990) + "\n", count: 20),
    ])
    func hostilDeprisa(_ s: String) {
        let t = ContinuousClock().measure { _ = leer(s) }
        #expect(t < .seconds(1), "\(t)")
        #expect(leer(s).count <= BloquesMarkdown.bloquesMax * 2 + 2)
    }

    /// 20 KB arriving in 500 tokens (it took 9.9 s in all before the blocks, 4 s now; the shared CI Macs
    /// need 6 to 9.3 s). Its budget is this thread's own time, and it takes turns with the heavy
    /// counting suites (`.sinCompetir`). Between tokens it lets the main thread go, as in the app: held
    /// for the whole of it, the deadlines of every other test ran out.
    @Test(.sinCompetir) func veinteKBEnQuinientosTrozos() async {
        let parte = "## Título\n\nUn párrafo con **negrita**, `código` y [enlace](https://fogar.example/a) que sigue.\n\n- uno\n- dos\n\n| a | b |\n|--|--|\n| 1 | 2 |\n\n"
        let s = String(repeating: parte, count: 20_000 / parte.utf8.count)
        var t = Duration.zero
        for n in 1...500 {
            let antes = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            _ = RespuestaMarkdown.plano(String(s.prefix(s.count * n / 500)))
            t += .nanoseconds(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - antes)
            await Task.yield()
        }
        #expect(t < .seconds(15), "\(t)")
    }
}
