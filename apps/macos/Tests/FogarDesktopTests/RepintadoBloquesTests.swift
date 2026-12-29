import Foundation
import Testing
@testable import FogarDesktop

// The work `RespuestaBloques` does for a reply's text blocks on each render (H5 batch A,
// `informes/agent/zonas/H5-refuta.md` §4): how many `AttributedString`s it builds, and proof that
// what it shows and what VoiceOver reads are exactly what the earlier code produced.
//
// Every count is printed as `REPINTADO work=…` so the CI log can be grepped, next to the baseline
// in `RepintadoTests.swift`.

@Suite(.serialized, .sinCompetir) struct RepintadoBloques {
    /// The texts `RespuestaBloques.body` hands to `prosa` for `bloques`, in order: each paragraph
    /// and heading, each list item, and those inside a quote. Code, tables and rules have none.
    static func prosas(_ bloques: [Bloque]) -> [String] {
        bloques.flatMap { b -> [String] in
            switch b {
            case .parrafo(let t), .titulo(_, let t): [t]
            case .lista(let items): items.map(\.texto)
            case .cita(let dentro): Self.prosas(dentro)
            case .codigo, .tabla, .regla: []
            }
        }
    }

    /// Where a text block sits in the view, and the Markdown it gets.
    struct Lugar: Equatable {
        let camino: String
        let markdown: String
    }

    /// Each text block of `bloques` by where it sits in the view (`RespuestaBloques`' `ForEach` by
    /// offset, the list's `ForEach`, a quote's own `RespuestaBloques`), in `prosas`' order.
    static func caminos(_ bloques: [Bloque], en prefijo: String = "") -> [Lugar] {
        var salida: [Lugar] = []
        for (n, b) in bloques.enumerated() {
            switch b {
            case .parrafo(let t):
                salida.append(Lugar(camino: "\(prefijo)\(n)p", markdown: t))
            case .titulo(_, let t):
                salida.append(Lugar(camino: "\(prefijo)\(n)t", markdown: t))
            case .lista(let items):
                for (i, e) in items.enumerated() { salida.append(Lugar(camino: "\(prefijo)\(n)l\(i)", markdown: e.texto)) }
            case .cita(let dentro):
                salida += Self.caminos(dentro, en: "\(prefijo)\(n)c/")
            case .codigo, .tabla, .regla:
                break
            }
        }
        return salida
    }

    /// What `prosa` did before batch A: the text built for the view, and built again for its label.
    static func viejo(_ t: String, tarjetas: Bool) -> (md: AttributedString, hablado: String) {
        let md = RespuestaMarkdown.texto(t, tarjetas: tarjetas)
        let hablado = RespuestaMarkdown.hablado(RespuestaMarkdown.texto(t, tarjetas: tarjetas))
        return (md, hablado)
    }

    /// Paragraphs, lists, headings, quotes, code, tables, links of every kind, emoji, CRLF, an
    /// over-long line and Markdown left open.
    static let corpus: [String] = [
        "",
        "Hola.",
        "uno\ndos\n\ntres",
        "Pon **la luz** al *60 %* con `ha_call_service`.",
        "## Hoy\n- leche\n* **huevos**\n  + pan\n1. uno\n2) dos\n---\nfin",
        "# Uno\n### Tres\n###### Seis\n#sin espacio",
        "Mira:\n```swift\nlet x = **1**\n```\nfin",
        "> cita con [enlace](https://fogar.example/a)\n> - y lista\n>> y otra cita",
        "| PR | Estado |\n|:--|--:|\n| [#1](https://github.com/fogarhome/fogar-gateway/pull/1) | abierta |",
        "[web](https://fogar.example/a) y [mal](javascript:alert(1)) y [fichero](file:///etc/hosts)",
        "Entra en [https://banco.example](https://otra.example/login) ya, o en [www.fogar.example](https://fogar.example/a)",
        "[**https://banco.example**](https://otra.example) y [Ve a fogar.example.](https://www.fogar.example)",
        "Ve https://github.com/fogarhome/fogar-gateway/pull/527 y [el arreglo](https://github.com/otra/cosa/issues/9)",
        "Y [#522](https://github.com/fogarhome/fogar-agent/pull/522) y https://github.com/fogarhome/fogar-agent",
        "Emoji: 👩‍👩‍👧‍👦 🇪🇸 ❤️ 1️⃣ y **🔥 fuego** en `🧪`",
        "Sin cerrar: **negrita, *cursiva, `código, [enlace](https://fogar.ex",
        "Línea\r\ncon CRLF\r\n- y lista\r\n",
        String(repeating: "a", count: BloquesMarkdown.lineaMax + 1),
    ]

    /// A reply with a bit of everything, read at every prefix as it would arrive.
    static let muestra = """
        ## Hecho 🔥

        He bajado la calefacción a **20 °C** y apagado *la luz* del salón. Los cambios están en \
        [el panel](https://fogar.example/casa) y en https://github.com/fogarhome/fogar-gateway/pull/527.

        - Luces: `apagadas` 💡
        - Puertas: cerradas
          1. principal
          2. garaje ([#12](https://github.com/fogarhome/fogar-agent/issues/12))

        > Ojo: [https://banco.example](https://otra.example/login) no es tu banco.

        ```yaml
        alias: salon_noche
        ```

        | Sala | Temp |
        |:--|--:|
        | salón | 20 °C |

        ¿Algo más? 👩‍👩‍👧‍👦
        """

    /// Every prefix of `s`, by characters.
    static func prefijos(_ s: String) -> [String] {
        var salida: [String] = []
        var actual = ""
        for c in s {
            actual.append(c)
            salida.append(actual)
        }
        return salida
    }

    /// Every text `prosa` would receive while `muestra` arrives, plus the corpus and the raw prefixes.
    static func textos() -> [String] {
        let fuentes = Self.corpus + Self.prefijos(Self.muestra)
        return fuentes + fuentes.flatMap { Self.prosas(BloquesMarkdown.leer($0)) }
    }

    /// The label is said from the very `AttributedString` the view shows, and both are what the
    /// earlier code produced, byte for byte, finished or not.
    @Test func elTextoYLaEtiquetaNoCambian() {
        var comparados = 0
        var distintos: [String] = []
        for t in Self.textos() {
            for tarjetas in [false, true] {
                let nuevo = RespuestaBloques.pintado(t, tarjetas: tarjetas)
                let antes = Self.viejo(t, tarjetas: tarjetas)
                comparados += 1
                let igual = nuevo.md == antes.md
                    && Array(String(nuevo.md.characters).utf8) == Array(String(antes.md.characters).utf8)
                    && Array(nuevo.hablado.utf8) == Array(antes.hablado.utf8)
                    && nuevo.md.runs.count == antes.md.runs.count
                if !igual { distintos.append("\(tarjetas) \(t.debugDescription)") }
            }
        }
        #expect(distintos.isEmpty, "\(distintos.count) of \(comparados) differ, first: \(distintos.first ?? "")")
        #expect(comparados > 1000)
    }

    /// `caminos` lists the same texts as `prosas`, in the same order.
    @Test func losCaminosSonLasProsas() {
        for t in Self.corpus + Self.prefijos(Self.muestra) {
            let bloques = BloquesMarkdown.leer(t)
            #expect(Self.caminos(bloques).map(\.markdown) == Self.prosas(bloques))
        }
    }

    /// The badges really are in the corpus, and VoiceOver says them as before («PR …»).
    @Test func lasInsigniasSeDicen() {
        let t = "Ve https://github.com/fogarhome/fogar-gateway/pull/527"
        let p = RespuestaBloques.pintado(t, tarjetas: true)
        #expect(RespuestaTexto.refs(p.md).count == 1)
        #expect(p.hablado == "Ve PR fogar-gateway#527")
        #expect(RespuestaBloques.pintado(t, tarjetas: false).hablado == t)
    }

    /// The badges' task is not needed mid-reply: built without badges, no text of the corpus at any
    /// prefix has a GitHub ref, so `pedir` would ask nothing. Finished, it is keyed on the text.
    @Test func sinInsigniasNoHayNadaQuePedir() {
        var conRefs = 0
        for t in Self.textos() {
            let md = RespuestaMarkdown.texto(t, tarjetas: false)
            #expect(RespuestaTexto.refs(md).isEmpty, "\(t.debugDescription)")
            #expect(RespuestaTexto.peticion(md, tarjetas: false) == nil)
            let terminado = RespuestaMarkdown.texto(t, tarjetas: true)
            #expect(RespuestaTexto.peticion(terminado, tarjetas: true) == terminado)
            if !RespuestaTexto.refs(terminado).isEmpty { conRefs += 1 }
        }
        #expect(conRefs > 0, "the corpus has badges once finished")
    }

    /// How many times the badges' task is restarted on the blocks already shown while the long
    /// reply of `RepintadoTests.swift` streams, and once it finishes: before keyed on `md`, after
    /// on `peticion`. Modelled from the keys; SwiftUI restarts a `task(id:)` when its key changes.
    @Test func reiniciosDeLaTareaDeInsignias() {
        let respuesta = RepintadoPorToken.respuesta()
        let tokens = RepintadoPorToken.trocear(respuesta, en: RepintadoPorToken.tokens)
        var hastaAhora = ""
        var antes: [String: AttributedString] = [:]
        var antesPeticion: [String: AttributedString?] = [:]
        var viejos = 0
        var nuevos = 0
        var alTerminar = 0
        for (n, token) in tokens.enumerated() {
            hastaAhora += token
            let tarjetas = n == tokens.count - 1
            var ahora: [String: AttributedString] = [:]
            var ahoraPeticion: [String: AttributedString?] = [:]
            for l in Self.caminos(BloquesMarkdown.leer(hastaAhora)) {
                let md = RespuestaBloques.pintado(l.markdown, tarjetas: tarjetas).md
                let peticion = RespuestaTexto.peticion(md, tarjetas: tarjetas)
                ahora[l.camino] = md
                // `updateValue`: a plain subscript assignment of `nil` would remove the key.
                ahoraPeticion.updateValue(peticion, forKey: l.camino)
                if let previo = antes[l.camino], previo != md { viejos += 1 }
                if let previa = antesPeticion[l.camino], previa != peticion {
                    nuevos += 1
                    if tarjetas { alTerminar += 1 }
                }
            }
            antes = ahora
            antesPeticion = ahoraPeticion
        }
        print("REPINTADO work=github-task-restarts before=\(viejos) after=\(nuevos) at_finish=\(alTerminar) tokens=\(tokens.count)")
        #expect(nuevos == alTerminar, "no restart while the reply is written")
        #expect(nuevos < viejos)
    }

    #if DEBUG
    /// One build per text block and render; the earlier code built two.
    @Test func unaConstruccionPorBloque() {
        var bloques = 0
        var nuevas = 0
        var viejas = 0
        for t in Self.corpus + Self.prefijos(Self.muestra) {
            for tarjetas in [false, true] {
                for p in Self.prosas(BloquesMarkdown.leer(t)) {
                    bloques += 1
                    let a = RespuestaMarkdown.construcciones
                    _ = RespuestaBloques.pintado(p, tarjetas: tarjetas)
                    let b = RespuestaMarkdown.construcciones
                    _ = Self.viejo(p, tarjetas: tarjetas)
                    let c = RespuestaMarkdown.construcciones
                    nuevas += b - a
                    viejas += c - b
                }
            }
        }
        let n = Double(max(bloques, 1))
        print("REPINTADO work=texto-builds-per-block before=\(Double(viejas) / n) after=\(Double(nuevas) / n) blocks=\(bloques)")
        #expect(bloques > 0)
        #expect(nuevas == bloques, "one build per block")
        #expect(viejas == 2 * bloques, "the earlier code built two")
    }

    /// The long reply of `RepintadoTests.swift`, streamed in 400 tokens: the builds of every
    /// render's text blocks, summed, before and after.
    @Test func construccionesDeUnaRespuestaLarga() {
        let respuesta = RepintadoPorToken.respuesta()
        let tokens = RepintadoPorToken.trocear(respuesta, en: RepintadoPorToken.tokens)
        var hastaAhora = ""
        var bloques = 0
        var nuevas = 0
        var viejas = 0
        // Modelled, not measured: `ProsaBloque` builds only when its `String` or `tarjetas` differ
        // from the last render at the same place, so a block that did not change is skipped.
        var cambiados = 0
        var antes: [String: String] = [:]
        var tarjetasAntes = false
        for (n, token) in tokens.enumerated() {
            hastaAhora += token
            // The last render is the finished reply, with its badges.
            let tarjetas = n == tokens.count - 1
            let bloquesAhora = BloquesMarkdown.leer(hastaAhora)
            var ahora: [String: String] = [:]
            for c in Self.caminos(bloquesAhora) {
                ahora[c.camino] = c.markdown
                if antes[c.camino] != c.markdown || tarjetas != tarjetasAntes { cambiados += 1 }
            }
            antes = ahora
            tarjetasAntes = tarjetas
            for p in Self.prosas(bloquesAhora) {
                bloques += 1
                let a = RespuestaMarkdown.construcciones
                _ = RespuestaBloques.pintado(p, tarjetas: tarjetas)
                let b = RespuestaMarkdown.construcciones
                _ = Self.viejo(p, tarjetas: tarjetas)
                let c = RespuestaMarkdown.construcciones
                nuevas += b - a
                viejas += c - b
            }
        }
        print("REPINTADO work=prose-builds before=\(viejas) after=\(nuevas) blocks=\(bloques) tokens=\(tokens.count)")
        print("REPINTADO work=prose-builds-changed-only modelled=\(cambiados) blocks=\(bloques) tokens=\(tokens.count)")
        #expect(hastaAhora == respuesta)
        #expect(nuevas == bloques)
        #expect(viejas == 2 * bloques)
        #expect(cambiados < bloques, "unchanged blocks are skipped")
    }
    #endif
}
