import Foundation
import Testing
@testable import FogarDesktop

/// A reply's Markdown: inline marks read, line breaks kept, lists and headings readable, web links
/// only, and never a broken view.
@Suite struct RespuestaMarkdownTests {
    func plano(_ s: String) -> String { RespuestaMarkdown.plano(s) }

    /// The intents of the run that holds `trozo`.
    func intencion(_ a: AttributedString, _ trozo: String) -> InlinePresentationIntent? {
        guard let r = a.range(of: trozo) else { return nil }
        return a[r].runs.first?.inlinePresentationIntent
    }

    @Test func marcasEnLinea() throws {
        let a = RespuestaMarkdown.texto("Pon **la luz** al *60 %* con `ha_call_service`.")
        #expect(String(a.characters) == "Pon la luz al 60 % con ha_call_service.")
        #expect(intencion(a, "la luz")?.contains(.stronglyEmphasized) == true)
        #expect(intencion(a, "60 %")?.contains(.emphasized) == true)
        #expect(intencion(a, "ha_call_service")?.contains(.code) == true)
    }

    @Test func losSaltosDeLineaSeQuedan() {
        #expect(plano("uno\ndos\n\ntres") == "uno\ndos\n\ntres")
    }

    @Test func listasYEncabezados() {
        let a = RespuestaMarkdown.texto("## Hoy\n- leche\n* **huevos**\n  + pan\n1. uno\n---")
        #expect(String(a.characters) == "Hoy\n• leche\n• huevos\n  • pan\n1. uno\n---")
        #expect(intencion(a, "Hoy")?.contains(.stronglyEmphasized) == true)
        #expect(intencion(a, "huevos")?.contains(.stronglyEmphasized) == true)
        #expect(plano("#sin espacio") == "#sin espacio", "not a heading")
        #expect(plano("**negrita** al empezar") == "negrita al empezar", "not a list item")
    }

    @Test func codigoEntreVallas() {
        let a = RespuestaMarkdown.texto("Mira:\n```\nlet x = **1**\n```\nfin")
        #expect(String(a.characters) == "Mira:\nlet x = **1**\nfin")
        #expect(intencion(a, "let x")?.contains(.code) == true)
    }

    @Test func soloEnlacesWeb() {
        let a = RespuestaMarkdown.texto("[web](https://fogar.example/a) y [mal](javascript:alert(1)) y [fichero](file:///etc/hosts)")
        #expect(String(a.characters) == "web y mal y fichero")
        #expect(a.runs.compactMap { $0.link } == [URL(string: "https://fogar.example/a")!])
        #expect(RespuestaMarkdown.esWeb(URL(string: "HTTP://x.example")!))
        #expect(!RespuestaMarkdown.esWeb(URL(string: "mailto:a@b.example")!))
    }

    /// Markdown cut mid-way (a reply still arriving) or nonsense is shown as it is, never lost.
    @Test func roto() {
        #expect(plano("**sin cerrar") == "**sin cerrar")
        #expect(plano("[a medias](https://") == "[a medias](https://")
        #expect(plano("```\nsin cerrar") == "sin cerrar")
        #expect(plano("") == "")
        #expect(RespuestaMarkdown.enLinea("\u{0}raro").characters.count >= 4)
    }

    /// Read once per text and kept for a while: the same reply gives the same text, also after the
    /// small store was emptied.
    @Test func leidaUnaVez() {
        let s = "Pon **la luz**"
        let a = RespuestaMarkdown.texto(s)
        for n in 0...RespuestaMarkdown.leidasMax { _ = RespuestaMarkdown.texto("relleno \(n)") }
        #expect(RespuestaMarkdown.texto(s) == a)
        #expect(plano(s) == "Pon la luz")
    }
}
