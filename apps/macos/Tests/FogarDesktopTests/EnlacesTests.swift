import Foundation
import Testing
@testable import FogarDesktop

/// Links as the dashboard shows them: a host after a link with its own words, and GitHub badges
/// read from the URL alone, only for a finished reply.
@Suite struct EnlacesTests {
    /// The gateway's shared cases, copied as they are from fogar-gateway
    /// `web/src/lib/githubLinks.json` (5.17.2): keep both in step.
    static let aceptados: [String] = [
        "https://github.com/fogarhome/fogar-gateway/pull/516",
        "https://github.com/Foo/Bar.js/issues/7",
        "https://github.com/a/b/pull/3/files",
        "https://github.com/a/b/pull/3/",
        "https://github.com/a/b/issues/3#issuecomment-1",
        "https://github.com/a/b/pull/3?w=1",
    ]
    static let rechazados: [String] = [
        "http://github.com/a/b/pull/1",
        "https://www.github.com/a/b/pull/1",
        "https://github.com.evil.example/a/b/pull/1",
        "https://user@github.com/a/b/pull/1",
        "https://github.com:443/a/b/pull/1",
        "https://github.com/a/b/pull/0",
        "https://github.com/a/b/pull/1234567890",
        "https://github.com/a/b/commit/abc",
        "https://github.com/a/b/pull/1/../../../x",
        "https://github.com/a/../pull/1",
        "https://github.com/a/./pull/1",
        "https://github.com/-a/b/pull/1",
        "https://github.com/a/b/pull/1 x",
        "https://gіthub.com/a/b/pull/1",
        "https://evil.example/?https://github.com/a/b/pull/1",
        "https://github.com/fogarhome",
    ]

    @Test func mismosCasosQueElGateway() {
        for u in Self.aceptados { #expect(RefGithub(u)?.numero != nil, "\(u)") }
        // A rejected one is neither a PR or issue nor a repo.
        for u in Self.rechazados { #expect(RefGithub(u) == nil, "\(u)") }
    }

    @Test func repos() {
        #expect(RefGithub("https://github.com/fogarhome/fogar-agent")?.tipo == .repo)
        #expect(RefGithub("https://github.com/apple/swift/")?.etiqueta == "apple/swift")
        #expect(RefGithub("https://github.com/settings/tokens") == nil)
        #expect(RefGithub("https://github.com/orgs/fogarhome") == nil)
        #expect(RefGithub("https://github.com/a/..") == nil)
    }

    @Test func etiquetas() {
        #expect(RefGithub("https://github.com/fogarhome/fogar-gateway/pull/516")?.etiqueta == "fogar-gateway#516")
        #expect(RefGithub("https://github.com/FogarHome/fogar-agent/issues/7")?.etiqueta == "fogar-agent#7")
        #expect(RefGithub("https://github.com/Foo/Bar.js/issues/7")?.etiqueta == "Foo/Bar.js#7")
    }

    func piezas(_ a: AttributedString) -> [Pieza.Tipo] { a.runs[Pieza.self].compactMap { $0.0 } }

    @Test func unaURLSueltaEsSoloElBadge() {
        let a = RespuestaMarkdown.texto("Mira https://github.com/fogarhome/fogar-gateway/pull/516.", tarjetas: true)
        #expect(String(a.characters) == "Mira fogar-gateway#516.")
        #expect(RespuestaMarkdown.hablado(a) == "Mira PR fogar-gateway#516.")
        #expect(a.runs.compactMap { $0.link } == [URL(string: "https://github.com/fogarhome/fogar-gateway/pull/516")!])
    }

    @Test func palabrasPropiasSeQuedanConElBadgeDetras() {
        let u = "https://github.com/fogarhome/fogar-agent/issues/9"
        #expect(RespuestaMarkdown.plano("[#9](\(u))") == "#9 (github.com)", "mid-stream")
        #expect(String(RespuestaMarkdown.texto("[#9](\(u))", tarjetas: true).characters) == "fogar-agent#9")
        let a = RespuestaMarkdown.texto("[el fallo del micro](\(u))", tarjetas: true)
        #expect(String(a.characters) == "el fallo del micro fogar-agent#9")
        #expect(RespuestaMarkdown.hablado(a) == "el fallo del micro Issue fogar-agent#9")
        // One piece: the space between the words and the badge is part of the same link.
        #expect(a.runs.allSatisfy { $0.link == URL(string: u) })
    }

    /// Mid-stream (no `tarjetas`) a GitHub link is a plain link: the URL may still be cut.
    @Test func sinTarjetasNoHayBadges() {
        let a = RespuestaMarkdown.texto("https://github.com/fogarhome/fogar-gateway/pull/516")
        #expect(String(a.characters) == "https://github.com/fogarhome/fogar-gateway/pull/516")
        #expect(piezas(a).isEmpty)
    }

    @Test func elHostVaDetrasDeLasPalabras() {
        let a = RespuestaMarkdown.texto("Lee [la guía](https://docs.example/x) o https://fogar.example/a")
        #expect(String(a.characters) == "Lee la guía (docs.example) o https://fogar.example/a")
        #expect(piezas(a) == [.anfitrion])
        #expect(RespuestaMarkdown.plano("[www.fogar.example](https://www.fogar.example/a)") == "www.fogar.example", "already named")
    }

    /// A look-alike GitHub link is no badge: it keeps its words and says its real host.
    @Test func unaImitacionNoEsBadge() {
        let a = RespuestaMarkdown.texto("[#1](https://github.com.evil.example/a/b/pull/1)", tarjetas: true)
        #expect(String(a.characters) == "#1 (github.com.evil.example)")
    }
}
