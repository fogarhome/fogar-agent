import FogarStandinKit
import FogarWire
import Foundation
import ImageIO
import PDFKit
import Testing

/// The files the viewer is tried with are what they say, and each way of failing is the agent's.
@Suite struct ArchivosSimuladosTests {
    private static func respuesta(_ r: [WireResponse]) -> (estado: UInt16, texto: String)? {
        var todo = "", estado: UInt16 = 0
        for case .gatewayPart(let p) in r { todo += p.text; estado = p.status }
        return estado == 0 ? nil : (estado, todo)
    }

    @Test func cadaUnoEsLoQueDice() throws {
        var c = ConversacionSimulada(ejemplos: true)
        c.ponerArchivos()
        #expect(c.lista.count == 4 && c.abrir("conv-archivos") == .conversationOpened)
        var datos: [String: Data] = [:]
        for case .message(let m) in c.entries {
            #expect(m.attachments.count > 1, "arrows have where to go")
            for a in m.attachments {
                let r = try #require(Self.respuesta(c.pedirArchivo("\(m.history_id ?? "")/\(a.index)")))
                let d = try #require(Data(base64Encoded: r.texto))
                #expect(r.estado == 200 && d.count == Int(a.size) && d.count < 6 << 20, "\(a.name)")
                datos[a.name] = d
                guard a.mime == "image/png" else { continue }
                let f = try #require(CGImageSourceCreateWithData(d as CFData, nil))
                let p = try #require(CGImageSourceCopyPropertiesAtIndex(f, 0, nil) as? [CFString: Any])
                #expect(p[kCGImagePropertyPixelWidth] as? UInt32 == a.width && p[kCGImagePropertyPixelHeight] as? UInt32 == a.height)
            }
        }
        func pdf(_ n: String) -> PDFDocument? { datos[n].flatMap(PDFDocument.init(data:)) }
        #expect(pdf("informe.pdf")?.pageCount == 12 && pdf("informe.pdf")?.page(at: 11)?.string?.contains("página 12") == true)
        #expect(pdf("informe.pdf")?.page(at: 0)?.annotations.contains { $0.type == "Link" } == true)
        #expect(pdf("roto.pdf") == nil)
        #expect(pdf("con-clave.pdf")?.isLocked == true && pdf("con-clave.pdf")?.unlock(withPassword: "fogar") == true)
        #expect(try #require(datos["registro.txt"]).count > 512 << 10, "more than is shown")
        #expect(String(data: try #require(datos["antiguo.csv"]), encoding: .utf8) == nil)
    }

    @Test func cadaFalloComoLoDaElAgente() throws {
        var c = ConversacionSimulada()
        c.ponerArchivos()
        for (modo, motivo) in [("offline", WireGatewayFailure.offline), ("timeout", .timeout), ("busy", .busy), ("grande", .tooLarge)] {
            c.falloArchivos = modo
            #expect(c.pedirArchivo("archivos-0q/0") == [.gatewayFailed(WireGatewayFailed(reason: motivo))])
        }
        for (modo, codigo) in [("404", "attachment_not_found"), ("502", "orchestrator_error"), ("409", "attachment_pending"),
                               ("410 attachment_expired", "attachment_expired"), ("500", "simulated")] {
            c.falloArchivos = modo
            let r = try #require(Self.respuesta(c.pedirArchivo("archivos-0q/0")))
            #expect(r.estado == UInt16(modo.prefix(3)) && r.texto.contains(codigo))
        }
        c.falloArchivos = "roto"
        #expect(Data(base64Encoded: try #require(Self.respuesta(c.pedirArchivo("archivos-0q/0"))).texto)?.count == 300)
        c.falloArchivos = nil
        #expect(Self.respuesta(c.pedirArchivo("archivos-0q/9"))?.estado == 404)
        #expect(Self.respuesta(c.pedirArchivo(nil))?.estado == 404)
    }
}

/// The files the stand-in leaves in its replies are the agent's: what comes can be asked for with
/// what the reply says of it, and what does not says why.
@Suite struct RespuestasConArchivosTests {
    private static func datos(_ c: ConversacionSimulada, _ f: WireReplyFile) -> Data? {
        guard let m = f.message_id, let i = f.index, case .gatewayPart(let p)? = c.pedirArchivo("\(m)/\(i)").first, p.status == 200 else { return nil }
        return c.archivo("\(m)/\(i)").flatMap { Data(base64Encoded: $0) }
    }

    @Test func cadaCasoTieneLoSuyo() throws {
        var c = ConversacionSimulada(ejemplos: true)
        c.ponerRespuestas()
        #expect(c.abrir("conv-respuestas") == .conversationOpened)
        var vistos: [WireTurn] = []
        for case .turn(let t) in c.entries { vistos.append(t) }
        #expect(vistos.count == CasoArchivos.allCases.count)
        for t in vistos {
            #expect(!t.files.isEmpty && t.files.count <= 8 && t.files_left_out == (t.files.count == 8 ? 3 : 0))
            for f in t.files {
                if f.error == nil { #expect(Self.datos(c, f)?.count == Int(f.size), "\(f.name)") } else { #expect(Self.datos(c, f) == nil) }
            }
        }
        let todos = vistos.flatMap(\.files)
        #expect(Set(todos.compactMap(\.error)) == ["attachment_pending", "attachment_not_delivered", "orchestrator_unavailable", "attachment_not_found",
                                                   "attachment_deleted", "attachment_expired", "attachment_too_large", "attachment_not_allowed"])
        #expect(vistos.contains { $0.reply.isEmpty } && todos.contains { $0.name.contains("../") } && todos.contains { $0.name.count > 200 })
        // Older pages carry theirs too.
        guard case .olderPage(let p) = c.masAntiguos() else { Issue.record("no page"); return }
        #expect(p.entries.contains { if case .turn(let t) = $0 { !t.files.isEmpty } else { false } })
    }

    /// Live: they come with the end of the turn, and one on its way comes, or not, later.
    @Test func elPendienteLlegaODeja() throws {
        for (caso, error) in [(CasoArchivos.pendiente, String?.none), (.falla, "attachment_not_delivered")] {
            var c = ConversacionSimulada()
            var envio = EnvioPorPartes(), lector = ConversacionIncremental()
            func mandar() {
                switch envio.trama(c.vista) {
                case .conversation(let v)?: lector.entera(v)
                case .conversationPatch(let p)?: #expect(lector.aplicar(p) != nil)
                default: break
                }
                #expect(lector.vista == c.vista)
            }
            let conv = c.crearVacio()
            _ = c.abrir(conv)
            let id = c.abrirTurno(source: .mine, en: conv)
            c.texto(id, "Aquí")
            c.entregar(id, caso)
            mandar()
            c.texto(id, " lo tienes") // a copy of the turn keeps them
            mandar()
            _ = c.cerrar(id, .done)
            mandar()
            let antes = try #require(c.turno(id)?.files)
            #expect(antes.contains { $0.error == "attachment_pending" && $0.index == nil })
            c.llegan(id)
            mandar()
            // Read again, it is history: another id, and no turn.
            guard case .turn(let t)? = c.entries.last else { Issue.record("no reply"); return }
            #expect(c.turno(id) == nil && t.turn_id.isEmpty && t.history_id == "\(id)a" && t.reply == "Aquí lo tienes")
            let luego = t.files
            #expect(luego.map(\.name) == antes.map(\.name) && luego.compactMap(\.error) == [error].compactMap { $0 })
            for f in luego where f.error == nil { #expect(Self.datos(c, f) != nil) }
        }
        #expect(CasoArchivos(pedido: "archivo pdf, por favor") == .pdf && CasoArchivos(pedido: "un archivo") == nil)
    }
}
