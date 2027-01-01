import AppKit
import FogarWire
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import FogarDesktop

private nonisolated let limites = LimitesAdjuntos(image_bytes: 250_000, image_side: 1200, pdf_bytes: 5 << 20, text_bytes: 256 << 10, count: 4, total_bytes: 6 << 20)

private nonisolated func carpeta() throws -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("fogar-adj-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: u, withIntermediateDirectories: false)
    return u
}

/// Noise (what compresses worst), half of it transparent.
nonisolated func ruido(_ w: Int, _ h: Int, tipo: UTType = .png, propiedades: [CFString: Any] = [:]) throws -> Data {
    var g = SystemRandomNumberGenerator()
    let c = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let p = try #require(c.data).bindMemory(to: UInt64.self, capacity: w * h / 2)
    for i in 0..<(w * h / 4) { p[i] = g.next() | 0xFF00_0000_FF00_0000 }
    let d = NSMutableData()
    let s = try #require(CGImageDestinationCreateWithData(d, tipo.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(s, try #require(c.makeImage()), propiedades as CFDictionary)
    #expect(CGImageDestinationFinalize(s))
    return d as Data
}

private nonisolated func motivo(_ e: Adjunto.Estado) -> String? { if case .no(let m) = e { m } else { nil } }

@Suite struct PrepararAdjuntos {
    @Test func unaFotoSaleReducidaDerechaYSinDecirDonde() async throws {
        let dir = try carpeta()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = dir.appendingPathComponent("IMG_1.JPG")
        // 6: taken with the phone upright, the pixels lying down.
        try ruido(2400, 1600, tipo: .jpeg, propiedades: [
            kCGImagePropertyOrientation: 6, kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 40.4, kCGImagePropertyGPSLatitudeRef: "N"],
        ]).write(to: u)
        let e = await Adjuntar.preparar(.archivo(u), limites)
        guard case .listo(let l) = e else { Issue.record("\(motivo(e) ?? "")"); return }
        #expect(l.nombre == "IMG_1.jpg" && l.mime == "image/jpeg" && l.datos.count <= limites.image_bytes)
        let f = try #require(CGImageSourceCreateWithData(l.datos as CFData, nil))
        let p = try #require(CGImageSourceCopyPropertiesAtIndex(f, 0, nil) as? [CFString: Any])
        let (w, h) = (try #require(p[kCGImagePropertyPixelWidth] as? Int), try #require(p[kCGImagePropertyPixelHeight] as? Int))
        #expect(h > w && h <= limites.image_side, "\(w)×\(h)")
        #expect(p[kCGImagePropertyGPSDictionary] == nil)
        #expect(max(try #require(l.miniatura).width, l.miniatura!.height) <= 72)
    }

    @Test func loTransparenteQuedaBlanco() async throws {
        guard case .listo(let l) = await Adjuntar.preparar(.imagen(try ruido(400, 400)), limites) else { Issue.record("no"); return }
        let i = try #require(NSBitmapImageRep(data: l.datos))
        #expect(i.pixelsWide == 400, "never made larger")
        #expect(try #require(i.colorAt(x: 200, y: 380)?.usingColorSpace(.sRGB)).brightnessComponent > 0.97)
    }

    @Test func loQueNoVaDicePorQue() async throws {
        let dir = try carpeta()
        defer { try? FileManager.default.removeItem(at: dir) }
        func con(_ n: String, _ d: Data) async throws -> Adjunto.Estado {
            let u = dir.appendingPathComponent(n)
            try d.write(to: u)
            return await Adjuntar.preparar(.archivo(u), limites)
        }
        guard case .listo(let bien) = try await con("lista.csv", Data("a;ñ".utf8)) else { Issue.record("csv"); return }
        #expect(bien.mime == "text/csv" && bien.datos == Data("a;ñ".utf8) && bien.duda == nil)
        #expect(motivo(try await con("latin.csv", Data([0x61, 0xF1, 0x62])))?.contains("UTF-8") == true)
        #expect(motivo(try await con("largo.txt", Data(count: limites.text_bytes + 1)))?.contains("el máximo son 256 KB") == true)
        #expect(motivo(try await con("vacio.md", Data())) != nil)
        #expect(motivo(try await con("hoja.xlsx", Data([1])))?.contains("PDF") == true)
        #expect(motivo(try await con("rota.png", Data([1, 2, 3]))) != nil)
        #expect(motivo(try await con("roto.pdf", Data("%PDF-nada".utf8))) != nil)
        #expect(motivo(await Adjuntar.preparar(.archivo(dir), limites)) != nil)
        // A page with no text in it: it goes, and it is said.
        let papel = NSMutableData()
        let c = try #require(CGContext(consumer: CGDataConsumer(data: papel)!, mediaBox: nil, nil))
        c.beginPDFPage(nil); c.endPDFPage(); c.closePDF()
        guard case .listo(let pdf) = try await con("escaneado.pdf", papel as Data) else { Issue.record("pdf"); return }
        #expect(pdf.mime == "application/pdf" && pdf.duda != nil)
    }

    @Test func losTopesDeTodosJuntos() {
        func a(_ n: Int) -> Adjunto { Adjunto(nombre: "x", estado: .listo(.init(nombre: "x", mime: "application/pdf", datos: Data(count: n)))) }
        let cinco = (0..<5).map { _ in a(10) }
        #expect(Adjuntar.problemas(Array(cinco.prefix(4)), limites).isEmpty)
        #expect(Set(Adjuntar.problemas(cinco, limites).keys) == [cinco[4].id])
        let dos = [a(4 << 20), a(3 << 20)]
        #expect(Adjuntar.problemas(dos, limites)[dos[1].id]?.contains("6 MB") == true)
        #expect(Adjuntar.peso(5 << 20) == "5 MB" && Adjuntar.peso(5_600_000) == "5,3 MB" && Adjuntar.peso(3) == "1 KB")
        #expect(Adjuntar.nombreArchivo("../.x/y", mime: "x/y") == "-.x-y" && Adjuntar.nombreArchivo("..", mime: "x/y") == "Archivo")
        #expect(Adjuntar.nombreArchivo("a/\u{338}b.PDF", mime: "application/pdf").unicodeScalars.contains("/") == false)
        #expect(Adjuntar.nombreArchivo("foto.command", mime: "image/jpeg") == "foto.command.jpg" && Adjuntar.nombreArchivo("a.JPEG", mime: "image/jpeg") == "a.JPEG")
        // A mark that turns the text round makes an .exe read as a .pdf.
        #expect(Adjuntar.nombreArchivo("\u{202E}.factura\u{202E}\u{2066}\u{200F}\n\r\u{2028}\0\t.exe", mime: "x/y") == "factura.exe")
        #expect(Adjuntar.nombreArchivo("\u{202E}", mime: "x/y") == "Archivo" && Adjuntar.nombreArchivo("año 👨‍👩‍👧.txt", mime: "text/plain") == "año 👨‍👩‍👧.txt")
        #expect(Textos.medio("factura-de-la-luz-de-noviembre.pdf") == "factura-de-la-l…oviembre.pdf")
    }

    /// Whatever the gateway says, nothing overflows nor goes past what a message carries.
    @Test func losTopesDelGatewaySeAcotan() throws {
        let m = Int.max
        let l = try JSONDecoder().decode(LimitesAdjuntos.self, from: Data(#"{"image_bytes":-1,"image_side":\#(m),"pdf_bytes":\#(m),"text_bytes":5,"count":\#(m),"total_bytes":\#(m)}"#.utf8))
        #expect(l.image_bytes == 0 && l.image_side == 4096 && l.pdf_bytes == 13 << 19 && l.text_bytes == 5 && l.count == 8 && l.total_bytes == 13 << 19)
    }

    /// Said to be an image, it is decoded only if it is one of the three, and of a sensible size.
    @Test func laImagenAjenaSeMiraAntes() throws {
        #expect(Adjuntar.miniatura(try ruido(40, 40), lado: 20)?.width == 20)
        #expect(Adjuntar.miniatura(try ruido(40, 40, tipo: .tiff), lado: 20) == nil)
        #expect(Adjuntar.miniatura(Data([1, 2, 3]), lado: 20) == nil)
        // A few KB that would take 41 MB.
        let c = try #require(CGContext(data: nil, width: 6400, height: 6400, bitsPerComponent: 8, bytesPerRow: 6400, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        let d = NSMutableData()
        let s = try #require(CGImageDestinationCreateWithData(d, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(s, try #require(c.makeImage()), nil)
        #expect(CGImageDestinationFinalize(s) && d.length < 1 << 20)
        #expect(Adjuntar.miniatura(d as Data, lado: 20) == nil)
    }

    @Test func guardarLoMarcaComoDeFuera() async throws {
        let dir = try carpeta()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = dir.appendingPathComponent("a.pdf")
        try await Adjuntar.guardar(Data([1, 2]), en: u)
        #expect(try Data(contentsOf: u) == Data([1, 2]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["a.pdf"])
        #expect(try URL(fileURLWithPath: u.path).resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
    }
}

/// The gateway behind the agent: what came up, and what it says.
private nonisolated final class Correo: @unchecked Sendable {
    private let lock = NSLock()
    private var trozos: [String] = []
    private var _cuerpos: [(chat: String, json: [String: Any])] = []
    private var _creados = 0
    private var _calla = false
    /// The agent asks for no part.
    var calla: Bool { get { lock.withLock { _calla } } set { lock.withLock { _calla = newValue } } }
    var hayTrozos: Bool { lock.withLock { !trozos.isEmpty } }
    private var chat = ""
    var cuerpos: [(chat: String, json: [String: Any])] { lock.withLock { _cuerpos } }
    var creados: Int { lock.withLock { _creados } }
    let respuesta: @Sendable (Int) -> WireResponse
    init(_ r: @escaping @Sendable (Int) -> WireResponse = { _ in parte(202, #"{"message_id":"m9"}"#) }) { respuesta = r }

    static func parte(_ s: UInt16, _ t: String) -> WireResponse { .gatewayPart(WireGatewayPart(status: s, text: t, last: true)) }

    func contestar(_ req: WireRequest) -> [WireResponse]? {
        lock.withLock {
            switch req {
            case .gatewayCall(let g) where g.op == .me:
                return [Self.parte(200, #"{"user":{"id":"u","role":"owner"},"features":["attachments"],"attachment_limits":{"image_bytes":250000,"image_side":1200,"pdf_bytes":5242880,"text_bytes":262144,"count":4,"total_bytes":6291456}}"#)]
            case .gatewayCall(let g) where g.op == .conversationCreate:
                _creados += 1
                return [Self.parte(201, #"{"id":"c-nuevo","agent":"main"}"#)]
            case .gatewayCall(let g) where g.op == .messageSend:
                (trozos, chat) = ([], g.id ?? "")
                return _calla ? [] : [.gatewayNext]
            case .gatewayCall(let g) where g.op == .messageFile:
                return [g.sub == "h1/0" ? Self.parte(200, "aG9sYQ==") : Self.parte(404, #"{"detail":"attachment_not_found"}"#)]
            case .gatewayBody(let b):
                trozos.append(b.text)
                guard b.last else { return [.gatewayNext] }
                let j = try? JSONSerialization.jsonObject(with: Data(trozos.joined().utf8)) as? [String: Any]
                _cuerpos.append((chat, j ?? [:]))
                return [respuesta(_cuerpos.count)]
            default: return nil
            }
        }
    }
}

@Suite(.serialized) struct EnviarAdjuntos {
    private func montar(_ correo: Correo, inicial: WireConversation = vista(), retiene: DispatchSemaphore? = nil) async throws -> (FakeAgent, ConversationLink, Conversacion) {
        let base = agenteConversacion(Registro(), inicial: inicial)
        let agente = try FakeAgent {
            if case .gatewayBody = $0 { _ = retiene?.wait(timeout: .now() + 20) }
            return correo.contestar($0) ?? base($0)
        }
        let (link, conv) = try await conectar(agente)
        #expect(await esperar { conv.cabecera != nil })
        #expect(!conv.puedeAdjuntar, "nobody said this gateway can")
        await conv.archivados.mirar(conv.pasarela)
        #expect(conv.puedeAdjuntar)
        return (agente, link, conv)
    }

    private func poner(_ conv: Conversacion, _ textos: [String]) async throws {
        let dir = try carpeta()
        defer { try? FileManager.default.removeItem(at: dir) }
        let u = try textos.enumerated().map { i, t in
            let u = dir.appendingPathComponent("n\(i).txt")
            try Data(t.utf8).write(to: u)
            return u
        }
        conv.adjuntar(u.map(OrigenAdjunto.archivo))
        #expect(await esperar { conv.adjuntos.allSatisfy { $0.listo != nil } })
    }

    /// Its label is what it does: what is written under its name, VoiceOver reads as its value.
    @Test func laCajaDiceTambienLoQuePasa() async throws {
        let correo = Correo()
        let (agente, link, conv) = try await montar(correo, inicial: vista(id: nil))
        defer { link.stop(); withExtendedLifetime(agente) {} }
        try await poner(conv, ["1", "2", "3", "4", "5"])
        let w = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 700, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        defer { w.close() }
        w.contentView = NSHostingView(rootView: FichasAdjuntos().environment(conv))
        w.orderFrontRegardless()
        // SwiftUI says nothing until somebody reads the screen, and its nodes only answer by name.
        func leen(_ si: Bool) { NSApplication.shared.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: si, with: "AXEnhancedUserInterface") }
        leen(true)
        defer { leen(false) }
        func pide(_ e: NSObject, _ q: String) -> Any? { e.responds(to: Selector(q)) ? e.perform(Selector(q))?.takeUnretainedValue() : nil }
        func valores(_ e: Any?) -> [String: String] {
            guard let e = e as? NSObject else { return [:] }
            var r = (pide(e, "accessibilityChildren") as? [Any] ?? []).map(valores).reduce(into: [String: String]()) { $0.merge($1) { a, _ in a } }
            if let l = pide(e, "accessibilityLabel") as? String, l.hasPrefix("Abrir") { r[l] = pide(e, "accessibilityValue") as? String ?? "-" }
            return r
        }
        #expect(await esperar { valores(w.contentView).count == 5 })
        let v = valores(w.contentView)
        #expect(v["Abrir n0.txt"] == "1 KB" && v["Abrir n4.txt"] == "Como mucho, 4 por mensaje. Quítalo para enviar. 1 KB", "\(v)")
    }

    /// What waits in the box is looked at from what the app already has: nothing goes up or comes down for it.
    @Test func losDeLaCajaSeVenAntesDeEnviar() async throws {
        let correo = Correo()
        let (agente, link, conv) = try await montar(correo, inicial: vista(id: nil))
        defer { link.stop(); withExtendedLifetime(agente) {} }
        try await poner(conv, ["uno", "dos", "tres"])
        let v = conv.visor
        conv.ver(conv.adjuntos[1])
        #expect(await esperar { v.texto == "dos" })
        #expect(v.archivos.count == 3 && v.actual?.local == true && correo.cuerpos.isEmpty && correo.creados == 0)
        // Taken out, it closes; another one does not.
        conv.quitarAdjunto(conv.adjuntos[0].id)
        #expect(v.texto == "dos" && v.archivos.count == 2)
        conv.quitarAdjunto(conv.adjuntos[0].id)
        #expect(v.cerrado && conv.adjuntos.count == 1)
        // Sent in a chat that begins with it, it is still being read.
        conv.ver(conv.adjuntos[0])
        #expect(await esperar { v.texto == "tres" })
        await conv.enviar()
        #expect(await esperar { conv.adjuntos.isEmpty && correo.cuerpos.count == 1 })
        #expect(v.texto == "tres")
        v.quitar()
        #expect(v.cerrado && v.datos == nil)
    }

    @Test func vanEnterosYSinTexto() async throws {
        let correo = Correo()
        let (agente, link, conv) = try await montar(correo)
        defer { link.stop() }
        // Many parts, with a character of two bytes on most of the cuts, and what JSON escapes.
        let largo = String(repeating: "ñ\"/\\", count: 40_000)
        #expect(!conv.puedeEnviar)
        try await poner(conv, [largo, "dos"])
        #expect(conv.puedeEnviar, "no text needed")
        await conv.enviar(ya: false)
        #expect(conv.aviso == nil && conv.adjuntos.isEmpty)
        let c = try #require(correo.cuerpos.first)
        let a = try #require(c.json["attachments"] as? [[String: String]])
        #expect(c.chat == "c1" && c.json["text"] == nil && a.map { $0["name"] } == ["n0.txt", "n1.txt"])
        #expect(Data(base64Encoded: a[0]["data"] ?? "") == Data(largo.utf8))
        conv.texto = String(repeating: "ñ", count: 4000)
        try await poner(conv, ["x"])
        await conv.enviar()
        #expect(correo.cuerpos.last?.json["text"] as? String == String(repeating: "ñ", count: 4000))
        #expect(conv.texto.isEmpty)
        withExtendedLifetime(agente) {}
    }

    /// A new chat is created once, opened, and the message goes to it.
    @Test func enUnChatNuevo() async throws {
        let correo = Correo { $0 == 1 ? .gatewayFailed(WireGatewayFailed(reason: .timeout)) : Correo.parte(202, "{}") }
        let (agente, link, conv) = try await montar(correo, inicial: vista(id: nil))
        defer { link.stop() }
        conv.texto = "mira"
        try await poner(conv, ["x"])
        let caja = conv.caja
        await conv.enviar()
        #expect(await esperar { conv.cabecera?.id == "c-nuevo" })
        #expect(conv.aviso?.hasPrefix("Puede que se enviara") == true)
        #expect(conv.texto == "mira" && conv.adjuntos.count == 1 && conv.caja == caja, "nothing is lost")
        await conv.enviar()
        #expect(correo.creados == 1 && correo.cuerpos.map(\.chat) == ["c-nuevo", "c-nuevo"])
        #expect(conv.texto.isEmpty && conv.adjuntos.isEmpty && conv.aviso == nil)
        withExtendedLifetime(agente) {}
    }

    /// The agent takes one part at a time: none goes before it asks. Meanwhile only that chat waits.
    @Test func cadaTrozoCuandoLoPiden() async throws {
        let correo = Correo()
        correo.calla = true
        let (agente, link, conv) = try await montar(correo)
        defer { link.stop() }
        conv.texto = "mira"
        try await poner(conv, ["a"])
        let sube = Task { await conv.enviar() }
        #expect(await esperar { conv.enviando })
        try await Task.sleep(for: .milliseconds(200))
        #expect(!correo.hayTrozos)
        conv.quitarAdjunto(conv.adjuntos[0].id)
        #expect(conv.adjuntos.count == 1, "it may be there already")
        await conv.abrir("c2")
        #expect(await esperar { conv.cabecera?.id == "c2" })
        conv.texto = "otra cosa"
        #expect(conv.puedeEnviar && !conv.enviando)
        // A sign-out while it goes up leaves nothing of it.
        conv.olvidarCuenta()
        link.stop()
        sube.cancel()
        withExtendedLifetime(agente) {}
    }

    /// Sent from a new chat, and gone to another while it went up: nothing comes back to the box.
    @Test func loEnviadoNoVuelveALaCaja() async throws {
        let correo = Correo(), paso = DispatchSemaphore(value: 0)
        let (agente, link, conv) = try await montar(correo, inicial: vista(id: nil), retiene: paso)
        defer { link.stop() }
        conv.texto = "mira"
        try await poner(conv, ["x"])
        let sube = Task { await conv.enviar() }
        #expect(await esperar { conv.cabecera?.id == "c-nuevo" })
        await conv.abrir("c2")
        #expect(await esperar { conv.cabecera?.id == "c2" })
        #expect(correo.cuerpos.isEmpty, "still on its way")
        conv.texto = "de c2"
        paso.signal()
        await sube.value
        #expect(correo.cuerpos.count == 1)
        await conv.abrir("c-nuevo")
        #expect(await esperar { conv.cabecera?.id == "c-nuevo" })
        #expect(conv.texto.isEmpty && conv.adjuntos.isEmpty)
        // What is written while one goes up stays; what went does not.
        conv.texto = "mira"
        try await poner(conv, ["x"])
        let otra = Task { await conv.enviar() }
        #expect(await esperar { conv.enviando })
        conv.texto = "mira y esto"
        await conv.abrir("c2")
        #expect(await esperar { conv.cabecera?.id == "c2" })
        paso.signal()
        await otra.value
        await conv.abrir("c-nuevo")
        #expect(await esperar { conv.cabecera?.id == "c-nuevo" })
        #expect(conv.texto == "y esto" && conv.adjuntos.isEmpty)
        withExtendedLifetime(agente) {}
    }

    /// Too large for the agent: it did not go. An answer that cannot be read: it may have.
    @Test func loQueNoSeSabeSeDice() async throws {
        let correo = Correo { .gatewayFailed(WireGatewayFailed(reason: $0 == 1 ? .invalid : .tooLarge)) }
        let (agente, link, conv) = try await montar(correo)
        defer { link.stop() }
        try await poner(conv, ["a"])
        await conv.enviar()
        #expect(conv.aviso?.hasPrefix("No se envió") == true)
        await conv.enviar()
        #expect(conv.aviso?.hasPrefix("Puede que se enviara") == true && conv.adjuntos.count == 1)
        withExtendedLifetime(agente) {}
    }

    /// Rows go by position: what tells two images apart is the chat and the message.
    @Test func cadaImagenEsLaSuya() async throws {
        let foto = try ruido(40, 40).base64EncodedString()
        let base = agenteConversacion(Registro(), inicial: vista())
        let agente = try FakeAgent { req in
            guard case .gatewayCall(let g) = req, g.op == .messageFile else { return base(req) }
            return [g.id == "c1" ? Correo.parte(200, foto) : Correo.parte(404, "{}")]
        }
        let (link, conv) = try await conectar(agente)
        defer { link.stop() }
        #expect(await esperar { conv.cabecera?.id == "c1" })
        let a = WireAttachment(index: 0, name: "a.png", mime: "image/png", size: 4, width: 40, height: 40)
        func m(_ id: String, _ h: String?) -> WireMessage {
            WireMessage(id: id, text: "", mine: true, from_name: nil, state: .past, error_code: nil, history_id: h, attachments: [a])
        }
        let clave = conv.clave(a, de: m("m1", nil))
        #expect(clave == conv.clave(a, de: m("m1", "h1")), "the same one, now in the history")
        #expect(clave != conv.clave(a, de: m("m2", nil)))
        #expect(try await conv.miniatura(a, de: m("m1", nil)).width == 40)
        await conv.abrir("c2")
        #expect(await esperar { conv.cabecera?.id == "c2" })
        #expect(clave != conv.clave(a, de: m("m1", nil)))
        await #expect(throws: FalloPasarela.rechazado(404, codigo: nil)) { try await conv.miniatura(a, de: m("m1", nil)) }
        withExtendedLifetime(agente) {}
    }

    @Test func elRechazoSeDiceEnSuFicha() async throws {
        let correo = Correo { n in
            n == 1 ? Correo.parte(422, #"{"detail":{"code":"unsupported_attachment","index":1}}"#)
                : Correo.parte(413, #"{"detail":{"code":"attachment_too_large","limit":"total_bytes","max":6291456}}"#)
        }
        let (agente, link, conv) = try await montar(correo)
        defer { link.stop() }
        try await poner(conv, ["a", "b"])
        await conv.enviar()
        #expect(conv.adjuntos[0].listo != nil && conv.adjuntos[1].listo == nil && conv.aviso == nil)
        #expect(!conv.puedeEnviar)
        conv.quitarAdjunto(conv.adjuntos[1].id)
        await conv.enviar()
        #expect(conv.aviso?.contains("6 MB") == true && conv.adjuntos.count == 1)
        withExtendedLifetime(agente) {}
    }

    /// Like the text: each chat keeps its own, and nothing is left for the next account.
    @Test func cadaChatGuardaLosSuyos() async throws {
        let (agente, link, conv) = try await montar(Correo())
        defer { link.stop() }
        try await poner(conv, ["a"])
        await conv.abrir("c2")
        #expect(await esperar { conv.cabecera?.id == "c2" })
        #expect(conv.adjuntos.isEmpty)
        await conv.abrir("c1")
        #expect(await esperar { conv.adjuntos.count == 1 })
        conv.olvidarCuenta()
        #expect(conv.adjuntos.isEmpty && !conv.puedeAdjuntar)
        withExtendedLifetime(agente) {}
    }

    @Test func pegarNoSeQuedaElTexto() async throws {
        let (agente, link, conv) = try await montar(Correo())
        defer { link.stop() }
        let p = NSPasteboard(name: NSPasteboard.Name("fogar-adj-\(UUID().uuidString)"))
        defer { p.releaseGlobally() }
        p.clearContents(); p.setString("hola", forType: .string)
        #expect(!conv.pegar(p))
        // A spreadsheet copies its cells as text and as a picture.
        p.setData(try ruido(40, 40), forType: .png)
        #expect(!conv.pegar(p) && conv.adjuntos.isEmpty)
        p.clearContents(); p.setData(try ruido(40, 40), forType: .png)
        #expect(conv.pegar(p) && conv.adjuntos.count == 1)
        p.clearContents(); p.writeObjects([URL(fileURLWithPath: "/etc/hosts") as NSURL])
        #expect(conv.pegar(p) && conv.adjuntos.last?.nombre == "hosts")
        p.clearContents(); p.writeObjects([URL(string: "https://fogar.home/x")! as NSURL])
        #expect(!conv.pegar(p), "a link is text")
        withExtendedLifetime(agente) {}
    }

    @Test func unoDelChatSeGuarda() async throws {
        let (agente, link, conv) = try await montar(Correo())
        defer { link.stop() }
        let dir = try carpeta()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = WireAttachment(index: 0, name: "a.txt", mime: "text/plain", size: 4, width: nil, height: nil)
        let u = dir.appendingPathComponent("a.txt")
        func de(_ h: String) throws -> ArchivoVisible {
            try #require(conv.archivo(a, de: WireMessage(id: "", text: "", mine: true, from_name: nil, state: .past, error_code: nil, history_id: h, attachments: [a])))
        }
        #expect(await conv.guardar(try de("h1"), en: u) == nil)
        #expect(try Data(contentsOf: u) == Data("hola".utf8))
        #expect(await conv.guardar(try de("h2"), en: u) == "No se ha guardado. Este archivo ya no está disponible. Si lo tienes en el Mac, vuelve a adjuntarlo; si lo hizo Fogar, pídeselo otra vez.")
        // Withdrawn to be sent again, its files would be lost.
        let m = WireMessage(id: "m1", text: "", mine: true, from_name: nil, state: .pending, error_code: nil, history_id: nil, attachments: [a])
        #expect(!conv.puedeEnviarYa(pendiente: m) && m.enUnaLinea == "a.txt" && Textos.leido(m) == "Tú: Archivos: a.txt")
        withExtendedLifetime(agente) {}
    }
}
