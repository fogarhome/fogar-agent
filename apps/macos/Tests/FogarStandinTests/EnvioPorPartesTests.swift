import FogarStandinKit
import FogarWire
import Testing

/// The stand-in's patches rebuild exactly the view it holds, read with the app's own reader.
@Suite struct EnvioPorPartesTests {
    @Test func lasPartesRehacenLaVistaExacta() throws {
        var c = ConversacionSimulada(ejemplos: true)
        var envio = EnvioPorPartes()
        var lector = ConversacionIncremental()
        var enteras = 0, anadidos = 0, quitadas = 0

        func mandar() throws {
            guard let t = envio.trama(c.vista) else { return }
            switch t {
            case .conversation(let v): enteras += 1; lector.entera(v)
            case .conversationPatch(let p):
                if p.append != nil { anadidos += 1 }
                if p.drop > 0, p.keep > 0 { quitadas += 1 }
                #expect(lector.aplicar(p) != nil)
            default: Issue.record("unexpected frame")
            }
            #expect(lector.vista == c.vista)
        }

        try mandar()
        _ = c.abrir("conv-serie")
        try mandar()
        #expect(enteras == 2, "another conversation goes whole")
        _ = c.enviarTexto("hola")
        try mandar()
        let id = c.abrirTurno(source: .mine, en: "conv-serie")
        try mandar()
        c.paso(id, 1, .running, nombre: "exec", detalle: nil, entrada: nil)
        try mandar()
        // An emoji split in two and a combining accent: bytes are appended, not characters.
        for trozo in ["Hola", " 👩", "\u{200D}🚀", " e", "\u{301}", "\r", "\n", "fin"] {
            c.texto(id, trozo)
            try mandar()
        }
        c.paso(id, 1, .done, ms: 3)
        c.texto(id, " y más")
        try mandar()
        _ = c.cerrar(id, .done)
        try mandar()
        // Eight pieces, but the first also changes the turn's progress: that one goes in the tail.
        #expect(enteras == 2 && anadidos == 7)
        #expect(envio.trama(c.vista) == nil, "nothing changed, nothing sent")

        // Past the most the view holds, the oldest leave it and the rest is not sent again.
        #expect(quitadas == 0)
        for n in 0..<LimitesConversacion.entradasMax {
            _ = c.mensaje("m\(n)", en: "conv-serie", mio: true, de: nil)
            try mandar()
        }
        #expect(enteras == 2 && quitadas > 0)
        c.carga = .loading
        try mandar()
        #expect(enteras == 3, "loading or ready again goes whole")
    }
}
