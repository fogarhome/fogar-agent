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
