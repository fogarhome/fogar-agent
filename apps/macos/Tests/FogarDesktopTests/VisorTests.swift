import AppKit
import FogarWire
import ImageIO
import PDFKit
import Testing
import UniformTypeIdentifiers
@testable import FogarDesktop

/// Files that come when the test says.
private final class Grifo {
    private var esperan: [(id: String, k: CheckedContinuation<Result<Data, FalloPasarela>, Never>)] = []
    private(set) var pedidos: [String] = []
    private(set) var siguen: [String: () -> Bool] = [:]
    /// In every closure of its files: with the last of them, it goes.
    var testigo: Testigo? = Testigo()
    final class Testigo {}

    func archivo(_ id: String, mime: String = "text/plain", bytes: Int = 4) -> ArchivoVisible {
        ArchivoVisible(id: id, nombre: "\(id).x", mime: mime, bytes: bytes) { [weak self, testigo] sigue throws(FalloPasarela) in
            defer { withExtendedLifetime(testigo) {} }
            guard let self else { throw .sinAgente }
            pedidos.append(id)
            siguen[id] = sigue
            return try await withCheckedContinuation { self.esperan.append((id, $0)) }.get()
        }
    }

    func dar(_ id: String, _ r: Result<Data, FalloPasarela>) async {
        #expect(await esperar { self.esperan.contains { $0.id == id } })
        guard let i = esperan.firstIndex(where: { $0.id == id }) else { return }
        esperan.remove(at: i).k.resume(returning: r)
    }
    func dar(_ id: String, _ t: String) async { await dar(id, .success(Data(t.utf8))) }
}

extension Visor {
    var texto: String? { if case .listo(.texto(let t, _)) = estado { t } else { nil } }
    var fallo: FalloVisor? { if case .fallo(let f) = estado { f } else { nil } }
    var tarda: Bool? { if case .cargando(let t) = estado { t } else { nil } }
    var dibujo: CGImage? { if case .listo(.imagen(let i, _)) = estado { i } else { nil } }
    var cerrado: Bool { if case .cerrado = estado { true } else { false } }
}

/// A flat image, a few KB whatever its size.
private nonisolated func lisa(_ w: Int, _ h: Int, tipo: UTType = .png, orientacion: Int = 1) throws -> Data {
    let c = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
    let d = NSMutableData()
    let s = try #require(CGImageDestinationCreateWithData(d, tipo.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(s, try #require(c.makeImage()), [kCGImagePropertyOrientation: orientacion] as CFDictionary)
    #expect(CGImageDestinationFinalize(s))
    return d as Data
}

private nonisolated func papel(paginas: Int = 1, clave: String? = nil, enlace: Bool = false) throws -> Data {
    let d = NSMutableData()
    let info = clave.map { [kCGPDFContextUserPassword: $0, kCGPDFContextOwnerPassword: $0] as CFDictionary }
    let c = try #require(CGContext(consumer: CGDataConsumer(data: d)!, mediaBox: nil, info))
    for _ in 0..<paginas {
        c.beginPDFPage(nil)
        if enlace { c.setURL(URL(string: "https://fogar.example/x")! as CFURL, for: CGRect(x: 50, y: 50, width: 100, height: 20)) }
        c.endPDFPage()
    }
    c.closePDF()
    return d as Data
}

@Suite struct AbrirArchivos {
    @Test func seAbreSePasaYSeCierra() async throws {
        let g = Grifo(), v = Visor()
        #expect(v.cerrado && v.actual == nil && !v.puedeGuardar)
        v.abrir([g.archivo("a"), g.archivo("b"), g.archivo("c", mime: "application/zip")], en: 0)
        #expect(v.tarda == false && !v.puedeGuardar && !v.hayAnterior && v.haySiguiente)
        await g.dar("a", "uno")
        #expect(await esperar { v.texto == "uno" })
        #expect(v.datos == Data("uno".utf8) && v.puedeGuardar)
        v.anterior()
        #expect(v.texto == "uno" && g.pedidos == ["a"], "there is none before")
        v.siguiente()
        #expect(v.datos == nil && v.tarda == false, "the one before is gone first")
        await g.dar("b", "dos")
        #expect(await esperar { v.texto == "dos" })
        // Nothing to draw: said at once, and not brought until it is saved.
        v.siguiente()
        guard case .listo(.sinVista) = v.estado else { Issue.record("\(v.estado)"); return }
        #expect(v.puedeGuardar && !v.haySiguiente && g.pedidos == ["a", "b"])
        v.siguiente()
        #expect(v.posicion == 2)
        v.cerrar()
        #expect(v.cerrado && v.archivos.isEmpty && v.datos == nil)
        v.abrir([g.archivo("a")], en: 3)
        #expect(v.cerrado)
    }

    /// The one asked for last is the one seen, whatever comes first, fails or is cancelled.
    @Test func loViejoNoPisaALoActual() async throws {
        let g = Grifo(), v = Visor()
        v.abrir([g.archivo("a"), g.archivo("b")], en: 0)
        #expect(await esperar { g.pedidos == ["a"] })
        #expect(g.siguen["a"]?() == true)
        v.siguiente()
        #expect(g.siguen["a"]?() == false, "still in the queue, it is not brought")
        #expect(await esperar { g.pedidos == ["a", "b"] })
        await g.dar("b", "dos")
        #expect(await esperar { v.texto == "dos" })
        await g.dar("a", "tarde")
        try await Task.sleep(for: .milliseconds(100))
        #expect(v.texto == "dos" && v.datos == Data("dos".utf8))
        // And one that fails late.
        v.abrir([g.archivo("c")], en: 0)
        #expect(await esperar { g.pedidos.last == "c" })
        v.abrir([g.archivo("d")], en: 0)
        await g.dar("d", "cuatro")
        #expect(await esperar { v.texto == "cuatro" })
        await g.dar("c", .failure(.sinRespuesta))
        try await Task.sleep(for: .milliseconds(100))
        #expect(v.texto == "cuatro")
        // Closed while it comes: it does not open again.
        v.abrir([g.archivo("e")], en: 0)
        #expect(await esperar { g.pedidos.last == "e" })
        v.cerrar()
        await g.dar("e", "cinco")
        try await Task.sleep(for: .milliseconds(100))
        #expect(v.cerrado && v.datos == nil)
    }

    @Test func tardaYSeReintenta() async throws {
        let g = Grifo(), v = Visor(paciencia: .milliseconds(30))
        v.abrir([g.archivo("a")], en: 0)
        #expect(v.tarda == false)
        #expect(await esperar { v.tarda == true })
        await g.dar("a", .failure(.sinRespuesta))
        #expect(await esperar { v.fallo == .noLlega(.sinRespuesta) })
        #expect(!v.puedeGuardar && v.fallo?.reintentable == true)
        try await Task.sleep(for: .milliseconds(80))
        #expect(v.fallo != nil, "the clock of a finished load says nothing")
        v.reintentar()
        #expect(v.tarda == false)
        await g.dar("a", "ya")
        #expect(await esperar { v.texto == "ya" })
        v.reintentar()
        #expect(v.texto == "ya", "nothing failed")
    }

    /// The agent may still hold the one just dropped: asked again, not said.
    @Test func ocupadoEsperaUnPoco() async throws {
        let g = Grifo(), v = Visor()
        v.abrir([g.archivo("a")], en: 0)
        await g.dar("a", .failure(.ocupado))
        await g.dar("a", .failure(.ocupado))
        #expect(v.tarda != nil)
        await g.dar("a", "ya")
        #expect(await esperar { v.texto == "ya" })
        #expect(g.pedidos.count == 3)
    }

    @Test func cadaFalloDiceQuePasa() async throws {
        let v = Visor(), g = Grifo()
        func con(_ r: Result<Data, FalloPasarela>, _ mime: String = "text/plain") async -> FalloVisor? {
            v.abrir([g.archivo("a", mime: mime)], en: 0)
            await g.dar("a", r)
            _ = await esperar { v.tarda == nil }
            return v.fallo
        }
        #expect(await con(.failure(.rechazado(404, codigo: "attachment_not_found"))) == .yaNoExiste)
        #expect(await con(.failure(.rechazado(404, codigo: "Conversation not found"))) == .yaNoExiste)
        #expect(await con(.failure(.rechazado(404, codigo: "Not Found"))) == .noLlega(.rechazado(404, codigo: "Not Found")), "a gateway without the route")
        #expect(await con(.failure(.rechazado(410, codigo: "attachment_deleted"))) == .borrado)
        #expect(await con(.failure(.rechazado(410, codigo: "attachment_expired"))) == .caducado)
        #expect(await con(.failure(.rechazado(410, codigo: "otra_cosa"))) == .noLlega(.rechazado(410, codigo: "otra_cosa")), "nothing is made up")
        #expect(await con(.failure(.rechazado(413, codigo: "attachment_too_large"))) == .demasiadoGrande)
        #expect(await con(.failure(.rechazado(422, codigo: "attachment_not_allowed"))) == .noPermitido)
        #expect(await con(.failure(.rechazado(404, codigo: "attachment_not_delivered"))) == .noEntregado)
        #expect(await con(.failure(.rechazado(409, codigo: "attachment_pending"))) == .llegando)
        #expect(await con(.failure(.demasiado)) == .demasiadoGrande)
        #expect(await con(.success(Data())) == .vacio)
        #expect(await con(.success(Data([0x61, 0xF1, 0x62]))) == .codificacion)
        #expect(v.puedeGuardar && v.datos?.count == 3, "it is here: it can be saved")
        #expect(await con(.success(Data([1, 2, 3])), "image/png") == .danado)
        #expect(await con(.success(try lisa(40, 40, tipo: .tiff)), "image/png") == .danado)
        #expect(await con(.success(try lisa(6400, 6400)), "image/png") == .imagenEnorme)
        #expect(await con(.success(Data("%PDF-nada".utf8)), "application/pdf") == .danado)
        #expect(await con(.success(try papel(clave: "x")), "application/pdf") == .conContrasena)
        #expect(await con(.success(Data())) == .vacio && v.puedeGuardar, "as from its row in the chat")
        // Known before asking.
        let antes = g.pedidos.count
        v.abrir([g.archivo("z", mime: "application/zip", bytes: ArchivoVisible.maxBytes + 1)], en: 0)
        #expect(v.fallo == .demasiadoGrande && g.pedidos.count == antes && !v.puedeGuardar)

        let todos: [FalloVisor] = [.yaNoExiste, .demasiadoGrande, .imagenEnorme, .vacio, .danado, .conContrasena, .codificacion]
            + [.sinAgente, .sinConexion, .sinRespuesta, .ocupado, .sinProteger, .ilegible, .noVale, .rechazado(403, codigo: nil),
               .rechazado(404, codigo: nil), .rechazado(502, codigo: "orchestrator_error"), .rechazado(503, codigo: "orchestrator_unavailable")].map(FalloVisor.noLlega)
            + [.borrado, .caducado, .noPermitido, .noEntregado, .llegando]
        for f in todos {
            let (t, d) = f.texto
            #expect(!t.isEmpty && !t.hasSuffix(".") && d.hasSuffix(".") && !(t + d).contains("enviado:") && !(t + d).contains("cambio"), "\(f)")
            #expect(!["UTF", "…"].contains { (t + d).contains($0) }, "\(f)")
            #expect(!f.reintentable || !f.guardable, "one way out at a time")
        }
        // What is gone or not allowed is not asked for again; what may come, is.
        for f in [FalloVisor.yaNoExiste, .borrado, .caducado, .noPermitido, .noEntregado, .demasiadoGrande, .noLlega(.rechazado(403, codigo: nil))] {
            #expect(!f.reintentable, "\(f)")
        }
        for (n, c) in [(429, "too_many_transfers"), (502, "orchestrator_error"), (503, "orchestrator_unavailable"), (503, "transfers_busy"), (500, "nuevo")] {
            #expect(FalloVisor(.rechazado(n, codigo: c)).reintentable)
        }
        #expect(FalloVisor.llegando.reintentable)
        // An unknown one says what the gateway asks to say of it: as `orchestrator_error`.
        #expect(FalloVisor(.rechazado(418, codigo: "nuevo")).texto == FalloVisor(.rechazado(502, codigo: "orchestrator_error")).texto)
    }

    /// Too many at once is no failure: it goes on loading and asks again.
    @Test func laPasarelaOcupadaEspera() async throws {
        let g = Grifo(), v = Visor(paciencia: .seconds(60))
        v.abrir([g.archivo("a")], en: 0)
        await g.dar("a", .failure(.rechazado(429, codigo: "too_many_transfers")))
        #expect(v.tarda == false)
        await g.dar("a", "ya")
        #expect(await esperar { v.texto == "ya" })
        #expect(g.pedidos.count == 2)
    }

    /// The document waits under an image, as it was; only the person's own close goes one at a time.
    @Test func laImagenVaEncimaDelDocumento() async throws {
        let g = Grifo(), v = Visor()
        let foto = try lisa(40, 40)
        var mueve: [String?] = []
        v.alMover = { mueve.append($0) }
        v.abrir([g.archivo("a"), g.archivo("f", mime: "image/png")], en: 0)
        #expect(mueve == ["a"] && v.documento?.actual.id == "a" && v.imagen == nil)
        await g.dar("a", "uno")
        #expect(await esperar { v.texto == "uno" })
        v.mandoDocumento.pagina = 7
        v.siguiente()
        #expect(v.documento?.actual.id == "a" && v.imagen?.actual.id == "f" && v.mando === v.mandoImagen)
        #expect(v.seMira("a") && v.seMira("f") && mueve.count == 1, "the panel stays")
        await g.dar("f", .success(foto))
        #expect(await esperar { v.imagen?.puedeGuardar == true })
        v.quitar()
        #expect(v.texto == "uno" && v.datos == Data("uno".utf8) && v.imagen == nil && v.mandoDocumento.pagina == 7 && v.vuelta == nil)
        #expect(g.pedidos == ["a", "f"], "it is not brought again")
        // Covered while it loads: it loads when it is seen again.
        v.abrir([g.archivo("b")], en: 0)
        #expect(await esperar { g.pedidos.last == "b" })
        v.abrir([g.archivo("f", mime: "image/png")], en: 0)
        await g.dar("f", .success(foto))
        v.quitar()
        #expect(v.tarda == false && v.actual?.id == "b")
        await g.dar("b", .failure(.sinRespuesta)) // the one that was dropped
        await g.dar("b", "dos")
        #expect(await esperar { v.texto == "dos" })
        v.quitar()
        #expect(v.cerrado && v.vuelta?.id == "b" && mueve == ["a", "b"])
        // Another chat or account: both go at once.
        v.abrir([g.archivo("a"), g.archivo("f", mime: "image/png")], en: 0)
        await g.dar("a", "uno")
        #expect(await esperar { v.texto == "uno" })
        v.siguiente()
        v.cerrar()
        #expect(v.cerrado && v.debajo == nil && v.documento == nil && v.vuelta?.id == "b")
        // From an image alone to a document: it takes the room of the chat, with nothing under.
        v.abrir([g.archivo("f", mime: "image/png"), g.archivo("a")], en: 0)
        #expect(v.documento == nil)
        v.siguiente()
        #expect(v.imagen == nil && v.debajo == nil && v.documento?.actual.id == "a" && mueve.last == "a")
        v.quitar()
        #expect(v.vuelta?.id == "f", "back to the one that was pressed")
    }

    @Test func elQueSeQuitaDeLaCajaSeOlvida() async throws {
        let v = Visor()
        func caja(_ id: String, _ mime: String = "text/plain", _ d: Data = Data("hola".utf8)) -> ArchivoVisible {
            ArchivoVisible(id: id, nombre: id, mime: mime, bytes: d.count, local: true) { _ in d }
        }
        let tres = [caja("a"), caja("b"), caja("c")]
        v.abrir(tres, en: 1)
        #expect(await esperar { v.texto == "hola" })
        v.olvidar("a")
        #expect(v.archivos.map(\.id) == ["b", "c"] && v.actual?.id == "b" && v.texto == "hola")
        v.olvidar("z")
        v.olvidar("b")
        #expect(v.cerrado && v.vuelta?.id == "b")
        // Under an image.
        v.abrir([caja("a"), caja("f", "image/png", try lisa(20, 20))], en: 0)
        #expect(await esperar { v.texto == "hola" })
        v.siguiente()
        v.olvidar("a")
        #expect(v.actual?.id == "f" && v.debajo == nil && v.archivos.map(\.id) == ["f"])
        // Larger than what the agent brings, but already here.
        v.abrir([caja("g", "text/plain", Data(repeating: 0x61, count: ArchivoVisible.maxBytes + 1))], en: 0)
        #expect(await esperar { v.puedeGuardar })
    }

    /// Open or closed, no file with it is written.
    @Test func nadaEnElDisco() async throws {
        let g = Grifo(), v = Visor(), marca = UUID().uuidString, empieza = Date()
        v.abrir([g.archivo("a", mime: "application/pdf"), g.archivo("b")], en: 0)
        await g.dar("a", .success(try papel() + Data("\n%\(marca)\n".utf8)))
        #expect(await esperar { v.puedeGuardar })
        v.siguiente()
        await g.dar("b", marca)
        #expect(await esperar { v.texto == marca })
        @concurrent func escritos() async -> [URL] {
            // Two levels, where a framework leaves its own; a folder changes when something is put in it.
            func nuevos(_ u: URL) -> [URL] {
                let todos = try? FileManager.default.contentsOfDirectory(at: u, includingPropertiesForKeys: [.contentModificationDateKey])
                return (todos ?? []).filter { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { $0 >= empieza } ?? false }
            }
            let arriba = nuevos(FileManager.default.temporaryDirectory)
            return (arriba + arriba.flatMap(nuevos)).filter { (try? Data(contentsOf: $0, options: .mappedIfSafe))?.range(of: Data(marca.utf8)) != nil }
        }
        #expect(await escritos().isEmpty)
        let testigo = FileManager.default.temporaryDirectory.appendingPathComponent("fogar-\(marca)")
        defer { try? FileManager.default.removeItem(at: testigo) }
        try Data(marca.utf8).write(to: testigo)
        #expect(await escritos().count == 1, "one that is there is found")
    }

    /// Closed, nothing of the file is left, and its name is in no description.
    @Test func alCerrarNoQuedaNada() async throws {
        let g = Grifo(), v = Visor()
        weak let testigo = g.testigo
        v.abrir([g.archivo("secreto", mime: "application/pdf"), g.archivo("otro", mime: "application/pdf")], en: 0)
        g.testigo = nil
        await g.dar("secreto", .success(try papel(paginas: 2)))
        #expect(await esperar { v.puedeGuardar })
        weak var doc: PDFDocument?
        if case .listo(.pdf(let d)) = v.estado { doc = d }
        #expect(doc?.pageCount == 2 && testigo != nil)
        let a = try #require(v.actual)
        #expect(!"\(a)".contains("secreto") && !String(reflecting: a).contains("secreto") && !"\([a])".contains("secreto"))
        _ = consume a
        v.cerrar()
        #expect(await esperar { doc == nil && testigo == nil })
    }
}

@Suite struct LeerContenido {
    private let hueco = CGSize(width: 300, height: 300)

    @Test func laImagenAlTamanoQueSeVe() async throws {
        let v = Visor(), g = Grifo()
        v.ajustar(a: CGSize(width: 9000, height: 9000)) // of one before, enlarged: it says nothing of this one
        v.abrir([g.archivo("a", mime: "image/jpeg")], en: 0)
        v.ajustar(a: CGSize(width: 300, height: 200))
        // 6: taken with the phone upright, the pixels lying down.
        await g.dar("a", .success(try lisa(1200, 800, tipo: .jpeg, orientacion: 6)))
        #expect(await esperar { v.dibujo != nil })
        guard case .listo(.imagen(let i, let entera)) = v.estado else { return }
        #expect(entera == CGSize(width: 800, height: 1200) && i.height == 200 && i.width < i.height, "\(entera) \(i.width)×\(i.height)")
        // Zoomed, it is decoded for it; smaller again, it stays; never past its own size.
        v.ajustar(a: CGSize(width: 600, height: 600))
        v.ajustar(a: CGSize(width: 900, height: 900))
        #expect(await esperar { v.dibujo?.height == 900 })
        v.ajustar(a: CGSize(width: 100, height: 100))
        v.ajustar(a: CGSize(width: 9000, height: 9000))
        #expect(await esperar { v.dibujo?.height == 1200 })
        v.ajustar(a: CGSize(width: 1, height: 1))
        v.cerrar()
        v.ajustar(a: CGSize(width: 9000, height: 9000))
        #expect(v.cerrado)
    }

    /// Nor does the size of a small one before: nobody has said how large this one is seen.
    @Test func elTamanoDeAntesNoCuenta() async throws {
        let v = Visor(), g = Grifo()
        v.ajustar(a: CGSize(width: 10, height: 10))
        v.abrir([g.archivo("a", mime: "image/jpeg")], en: 0)
        await g.dar("a", .success(try lisa(800, 1200, tipo: .jpeg)))
        #expect(await esperar { v.dibujo != nil })
        #expect(v.dibujo?.height == 1200)
    }

    /// Half of an image still says its type and its size: it is broken, not half a picture.
    @Test(arguments: [UTType.png, .jpeg]) func laImagenAMediasEstaDanada(tipo: UTType) async throws {
        let entera = try ruido(400, 400, tipo: tipo)
        guard case .imagen(let i, _) = try await ContenidoVisor.leer(entera, .imagen, hueco: hueco) else { Issue.record("no"); return }
        #expect(i.width == 300)
        for parte in [entera.count / 2, entera.count * 9 / 10] {
            await #expect(throws: FalloVisor.danado, "\(parte) of \(entera.count)") { try await ContenidoVisor.leer(entera.prefix(parte), .imagen, hueco: hueco) }
        }
    }

    /// The camera's thumbnail, whole inside its header, says nothing of the photo's own end.
    @Test func laMiniaturaDeDentroNoEsElFinal() async throws {
        let foto = try ruido(400, 400, tipo: .jpeg), dentro = try lisa(40, 40, tipo: .jpeg), largo = dentro.count + 2
        let entera = foto.prefix(2) + Data([0xFF, 0xEF, UInt8(largo >> 8), UInt8(largo & 0xFF)]) + dentro + foto.dropFirst(2)
        guard case .imagen = try await ContenidoVisor.leer(entera, .imagen, hueco: hueco) else { Issue.record("no"); return }
        await #expect(throws: FalloVisor.danado) { try await ContenidoVisor.leer(entera.prefix(entera.count / 2), .imagen, hueco: hueco) }
        // Only its last mark missing, the chat goes on showing it.
        #expect(await Adjuntar.pequena(entera.dropLast(2)) != nil)
    }

    @Test func elWebPTambien() async throws {
        // 24×16, made with cwebp: ImageIO does not write them.
        let d = try #require(Data(base64Encoded: "UklGRnoAAABXRUJQVlA4IG4AAAAQBACdASoYABAAPzmOvlOvKqcisAgB4CcJaQAD4QlaUWCurKLnzJlkdgD+3NTvSeVD8V3+Kxlo+50kpJu2TKU8N+H0/vjra1aU8OZ/e32tVzeYptuPXNrkwTw/7qZ/YvcUSWDJPVVb4L1alUAAAA=="))
        guard case .imagen(let i, _) = try await ContenidoVisor.leer(d, .imagen, hueco: hueco) else { Issue.record("no"); return }
        #expect(i.width == 24 && i.height == 16)
        await #expect(throws: FalloVisor.danado) { try await ContenidoVisor.leer(d.prefix(d.count - 4), .imagen, hueco: hueco) }
    }

    /// Links go; a form keeps what it was filled in with, and is only read.
    @Test func elPDFNoLlevaANingunSitio() async throws {
        let crudo = try #require(PDFDocument(data: try papel(paginas: 3, enlace: true)))
        let campo = PDFAnnotation(bounds: CGRect(x: 50, y: 200, width: 200, height: 30), forType: .widget, withProperties: nil)
        campo.widgetFieldType = .text
        campo.fieldName = "nombre"
        campo.widgetStringValue = "Ana"
        campo.action = PDFActionURL(url: try #require(URL(string: "https://fogar.example/y")))
        try #require(crudo.page(at: 1)).addAnnotation(campo)
        let d = try #require(crudo.dataRepresentation())
        let antes = try #require(PDFDocument(data: d))
        #expect((0..<3).allSatisfy { antes.page(at: $0)?.annotations.contains { $0.type == "Link" } == true }, "the sample has them")

        guard case .pdf(let doc) = try await ContenidoVisor.leer(d, .pdf, hueco: hueco) else { Issue.record("no"); return }
        let notas = (0..<3).flatMap { doc.page(at: $0)?.annotations ?? [] }
        #expect(doc.pageCount == 3 && notas.map(\.type) == ["Widget"])
        #expect(notas.first?.isReadOnly == true && notas.first?.action == nil && notas.first?.widgetStringValue == "Ana")
    }

    @Test func elTextoTalCualYConTope() async throws {
        func lee(_ d: Data) async throws -> (String, Bool)? {
            if case .texto(let t, let c) = try await ContenidoVisor.leer(d, .texto, hueco: hueco) { (t, c) } else { nil }
        }
        let html = "<script>alert(1)</script> **no** ![x](https://fogar.example/x.png)\r\n"
        let tal = try #require(try await lee(Data(html.utf8)))
        #expect(tal == (html, false))
        #expect(try await lee(Data([0xEF, 0xBB, 0xBF, 0x61]))?.0 == "a", "without the mark")
        let justo = try #require(try await lee(Data(repeating: 0x61, count: ContenidoVisor.maxTexto)))
        #expect(!justo.1)
        // The cut falls inside a character.
        let largo = try #require(try await lee(Data(("a" + String(repeating: "ñ", count: ContenidoVisor.maxTexto)).utf8)))
        #expect(largo.1 && largo.0.utf8.count == ContenidoVisor.maxTexto - 1 && largo.0.last == "ñ")
        // A strange byte past the cut is still a strange encoding.
        await #expect(throws: FalloVisor.codificacion) { try await lee(Data(repeating: 0x61, count: ContenidoVisor.maxTexto) + [0xF1, 0x62]) }
    }

    @Test func elCSVEnColumnas() {
        func c(_ s: String, cortado: Bool = false) -> String? { TablaCSV.columnas(s, cortado: cortado) }
        #expect(c("día;kWh;nota\r\nlunes;4,2;\r\nmartes;13,9;año 👨‍👩‍👧\r\n") == "día     kWh   nota\nlunes   4,2   \nmartes  13,9  año 👨‍👩‍👧\n")
        #expect(c("a,b\n1,2") == "a  b\n1  2\n" && c("a\tb\n1\t2\n") == "a  b\n1  2\n")
        #expect(c("día;4,2\nx;1,5\n") == "día  4,2\nx    1,5\n", "level with the decimals' comma")
        // Quotes: the separator, more quotes and a break in them; a row longer or shorter than the first.
        #expect(c("\"a;b\";c\n\"di \"\"ya\"\"\";\"uno\r\ndos\"\n1;2;3\n\nz") == "a;b      c\ndi \"ya\"  uno dos\n1        2        3\n\nz\n")
        #expect(c("a,b\n5\" tubo,\"x\ty\u{2028}z\"\n") == "a        b\n5\" tubo  x y z\n")
        // A very long cell goes past its column alone.
        let larga = String(repeating: "x", count: 500)
        #expect(c("a;b\n\(larga);1\nc;2\n") == "a" + String(repeating: " ", count: 33) + "b\n\(larga)  1\nc" + String(repeating: " ", count: 33) + "2\n")
        // Not one: as it is.
        #expect(c("solo\nuna\n") == nil && c("") == nil && c("a;b\n1;\"sin cerrar\n2;3\n") == nil)
        #expect(c("a;b\n1;\"a med", cortado: true) == "a  b\n1  a med\n" && c("a;b\n1", cortado: true) == "a  b\n1\n")
    }

    /// By its first rows, not only the first: a title over them, or decimals, have commas of their own.
    @Test func elSeparadorDelCSV() {
        func c(_ s: String) -> String? { TablaCSV.columnas(s, cortado: false) }
        #expect(c("Movimientos de enero, febrero y marzo\nfecha;concepto;importe\n02/01;luz;4,20\n03/01;agua;13,9\n")
            == "Movimientos de enero, febrero y marzo\nfecha  concepto  importe\n02/01  luz       4,20\n03/01  agua      13,9\n")
        #expect(c("Ana, Luis\nenero, febrero\nfecha;importe\n02/01;4,20\n") == "Ana, Luis\nenero, febrero\nfecha  importe\n02/01  4,20\n", "nor two of them")
        #expect(c("Movimientos\r\n\r\nfecha;importe\r\n02/01;4,20\r\n") == "Movimientos\n\nfecha  importe\n02/01  4,20\n", "a title without any")
        #expect(c("Fecha, hora, y lugar;Importe\n1 de enero;4,2\n") == "Fecha, hora, y lugar  Importe\n1 de enero            4,2\n" && c("Fecha, hora, y lugar;Importe\n") == "Fecha, hora, y lugar  Importe\n")
        #expect(c("día;4,2") == "día  4,2\n" && c("a;b\n1,5;2,5\n3,5;4,5\n") == "a    b\n1,5  2,5\n3,5  4,5\n" && c("1,5;2,5\n3,5;4,5\n") == "1,5  2,5\n3,5  4,5\n")
        #expect(c("a\tb\r\n1,5\t2\r\n") == "a    b\n1,5  2\n" && c("a,b\r\n1,2\r\n") == "a  b\n1  2\n" && c("nota,n\nuno; dos,2\n") == "nota      n\nuno; dos  2\n")
        #expect(c("kWh\n4,2\n3,9\n") == nil && c("solo\r\nuna\r\n") == nil, "a single column, its decimals whole")
        #expect(c("nota\nlimpiar\ncomprar pan, leche\nllamar\n") == nil, "nor does one sentence make another")
        #expect(c("a,b\n1,2\n3,4\n5,6\n") == "a  b\n1  2\n3  4\n5  6\n")
        // Only the first ten that say something.
        #expect(c(String(repeating: "\n", count: 20) + "a;b\n") == String(repeating: "\n", count: 20) + "a  b\n")
        #expect(c(String(repeating: "a;b\n", count: 10) + String(repeating: "x,y\n", count: 50))?.hasPrefix("a  b\n") == true)
        // Spaces before the quotes are not the cell's; inside, they are.
        #expect(c("a, \"b, c\", d\n1,  \" 2\",3\n") == "a  b, c   d\n1   2    3\n")
    }

    /// Half a megabyte with bad intentions: at once, and never much more text than there was.
    @Test func elCSVMalicioso() async throws {
        func hasta(_ s: String) -> String { String(String(repeating: s, count: ContenidoVisor.maxTexto / s.utf8.count + 1).utf8.prefix(ContenidoVisor.maxTexto)) ?? "" }
        let ancha = String(repeating: String(repeating: "x", count: 32) + ";", count: 500) + "\n"
        let malos = [hasta(";"), hasta("\""), hasta("\"\";"), hasta("\"a\"\"b;"), hasta("a;b\n"), ancha + hasta(String(repeating: ";", count: 499) + "\n").prefix(400_000), hasta(";\n"), "a;b\n" + String(repeating: " ", count: 200_000) + "x" + hasta("\"").prefix(300_000), "a;b\n" + hasta(" \""),
                     "a;b\n" + hasta("a\u{301}\u{301}"), "a;b\nz" + hasta("\u{301}")]
        for (i, m) in malos.enumerated() {
            let reloj = ContinuousClock(), empieza = reloj.now
            let r = TablaCSV.columnas(m, cortado: true), tarda = reloj.now - empieza
            print("CSV \(i) \(tarda) \(r?.utf16.count ?? -1)")
            #expect(tarda < .seconds(3) && r?.utf16.count ?? 0 <= TablaCSV.total, "\(i): \(tarda)")
        }
        #expect(TablaCSV.columnas(malos[0], cortado: true) == nil && TablaCSV.columnas(malos[5], cortado: true) == nil, "too wide, and too large")
        // Read as such only a CSV, and with its own bytes.
        let d = Data("a;b\n1;2\n".utf8)
        guard case .tabla("a  b\n1  2\n", cortado: false) = try await ContenidoVisor.leer(d, .texto, hueco: hueco, csv: true),
              case .texto("a;b\n1;2\n", cortado: false) = try await ContenidoVisor.leer(d, .texto, hueco: hueco),
              case .texto("solo\n", cortado: false) = try await ContenidoVisor.leer(Data("solo\n".utf8), .texto, hueco: hueco, csv: true) else { Issue.record("no"); return }
    }

    @Test func queSeVePorDentro() {
        let g = Grifo()
        func clase(_ m: String) -> ArchivoVisible.Clase? { g.archivo("a", mime: m).clase }
        #expect(["text/plain", "text/markdown", "text/csv", "application/json"].allSatisfy { clase($0) == .texto })
        #expect(clase("image/webp") == .imagen && clase("application/pdf") == .pdf)
        #expect(["image/svg+xml", "text/html", "application/zip", "application/octet-stream", ""].allSatisfy { clase($0) == nil })
    }
}

/// The whole way: the chat, the agent's socket and the viewer.
@Suite(.serialized) struct VisorDelChat {
    private static let adjuntos = [
        WireAttachment(index: 0, name: "a.txt", mime: "text/plain", size: 4, width: nil, height: nil),
        WireAttachment(index: 1, name: "b.txt", mime: "text/plain", size: 4, width: nil, height: nil),
        WireAttachment(index: 2, name: "c.txt", mime: "text/plain", size: 4, width: nil, height: nil),
    ]
    private static let mensaje = WireMessage(id: "m1", text: "", mine: true, from_name: nil, state: .past, error_code: nil, history_id: "h1", attachments: adjuntos)

    private func montar(pausa: Duration? = nil) async throws -> (FakeAgent, ConversationLink, Conversacion) {
        let base = agenteConversacion(Registro(), inicial: vista())
        let agente = try FakeAgent(pausa: { if case .gatewayCall = $0 { pausa } else { nil } }) { req in
            guard case .gatewayCall(let g) = req, g.op == .messageFile else { return base(req) }
            func parte(_ s: UInt16, _ t: String) -> [WireResponse] { [.gatewayPart(WireGatewayPart(status: s, text: t, last: true))] }
            return switch g.sub {
            case "h1/0": parte(200, "aG9sYQ==") // «hola»
            case "h1/1": [.gatewayFailed(WireGatewayFailed(reason: .tooLarge))]
            default: parte(404, #"{"detail":"attachment_not_found"}"#)
            }
        }
        let (link, conv) = try await conectar(agente)
        #expect(await esperar { conv.cabecera?.id == "c1" })
        return (agente, link, conv)
    }

    @Test func seVeSePasaYSeGuarda() async throws {
        let (agente, link, conv) = try await montar()
        defer { link.stop() }
        conv.ver(Self.adjuntos[0], de: Self.mensaje)
        #expect(conv.visor.archivos.map(\.nombre) == ["a.txt", "b.txt", "c.txt"])
        #expect(await esperar { conv.visor.texto == "hola" })
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("fogar-visor-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: u) }
        #expect(await conv.guardar(try #require(conv.visor.actual), en: u) == nil)
        #expect(try Data(contentsOf: u) == Data("hola".utf8) && conv.visor.guardando == nil)
        #expect(try u.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        conv.visor.siguiente()
        #expect(await esperar { conv.visor.fallo == .demasiadoGrande }, "the agent's own limit")
        conv.visor.siguiente()
        #expect(await esperar { conv.visor.fallo == .yaNoExiste })
        withExtendedLifetime(agente) {}
    }

    /// One question at a time, and why it was not saved is said of the file it happened to.
    @Test func guardarVariasVeces() async throws {
        let (agente, link, conv) = try await montar()
        defer { link.stop() }
        var preguntas: [String] = []
        var responde: CheckedContinuation<URL?, Never>?
        conv.donde = { n in preguntas.append(n); return await withCheckedContinuation { responde = $0 } }
        conv.ver(Self.adjuntos[0], de: Self.mensaje)
        #expect(await esperar { conv.visor.texto == "hola" })
        let a = try #require(conv.visor.actual)
        for _ in 0..<3 { conv.guardarAhora(a) }
        #expect(await esperar { responde != nil })
        try await Task.sleep(for: .milliseconds(50))
        #expect(preguntas == ["a.txt"])
        // On to another file while it is asked: the failure is of the one before.
        conv.visor.siguiente()
        #expect(await esperar { conv.visor.fallo != nil })
        responde?.resume(returning: URL(fileURLWithPath: "/no-existe/a.txt"))
        responde = nil
        #expect(await esperar { conv.aviso != nil || conv.visor.aviso != nil })
        #expect(conv.visor.aviso == nil && conv.aviso?.contains("a.txt") == true)
        // Its own, on it; and it can be asked again.
        conv.visor.anterior()
        #expect(await esperar { conv.visor.texto == "hola" })
        conv.guardarAhora(a)
        #expect(await esperar { responde != nil })
        responde?.resume(returning: URL(fileURLWithPath: "/no-existe/a.txt"))
        #expect(await esperar { conv.visor.aviso != nil })
        #expect(preguntas.count == 2 && conv.visor.aviso?.contains("a.txt") == false)
        withExtendedLifetime(agente) {}
    }

    @Test func seCierraConSuChatYSuCuenta() async throws {
        let (agente, link, conv) = try await montar()
        defer { link.stop() }
        conv.ver(Self.adjuntos[0], de: Self.mensaje)
        #expect(await esperar { conv.visor.texto == "hola" })
        link.recibir(.conversation(vista([turno("t1", outcome: .done)])))
        #expect(conv.visor.texto == "hola", "the same chat goes on")
        await conv.abrir("c2")
        #expect(await esperar { conv.cabecera?.id == "c2" })
        #expect(conv.visor.cerrado && conv.visor.datos == nil)

        conv.ver(Self.adjuntos[0], de: Self.mensaje)
        #expect(await esperar { conv.visor.texto == "hola" })
        let guardado = try #require(conv.visor.actual)
        conv.olvidarCuenta()
        #expect(conv.visor.cerrado && conv.visor.datos == nil && conv.visor.archivos.isEmpty)
        await #expect(throws: FalloPasarela.sinConexion) { try await guardado.pedir { true } }
        withExtendedLifetime(agente) {}
    }

    /// Esc: the take, then the search, what the screen has over it, the image and the document.
    @Test func escapeVaDeUnaEnUna() async throws {
        let (agente, link, conv) = try await montar()
        defer { link.stop() }
        let v = conv.visor
        let foto = try lisa(30, 30)
        func uno(_ id: String, _ mime: String, _ d: Data) -> ArchivoVisible { ArchivoVisible(id: id, nombre: id, mime: mime, bytes: d.count, local: true) { _ in d } }
        let dos = [uno("t", "text/plain", Data("hola".utf8)), uno("f", "image/png", foto)]
        v.abrir(dos, en: 0)
        #expect(await esperar { v.texto == "hola" })
        #expect(!conv.tecla(.escape), "not on screen")
        conv.aLaVista = true
        #expect(!conv.tecla(.escape, enLaConversacion: false) && v.abierto != nil)
        #expect(!conv.tecla(.derecha), "the keyboard is not in it")
        v.siguiente()
        conv.grabar()
        #expect(await esperar { conv.toma == .abierta })
        #expect(conv.tecla(.escape) && v.imagen != nil, "first, the take")
        #expect(await esperar { conv.toma == .ninguna })
        #expect(conv.tecla(.izquierda) && v.imagen == nil && v.actual?.id == "t")
        v.siguiente()
        v.mandoImagen.ampliado = true
        #expect(!conv.tecla(.izquierda), "larger, the arrows move over it")
        #expect(conv.tecla(.escape) && v.imagen == nil && v.documento != nil)
        v.mando.empezarBusqueda()
        var veces = 0
        conv.alEscape = { veces += 1; return veces == 1 }
        #expect(conv.tecla(.escape) && v.mando.busqueda == nil && veces == 0)
        #expect(conv.tecla(.escape) && v.documento != nil && veces == 1)
        #expect(conv.tecla(.escape) && v.cerrado)
        #expect(!conv.tecla(.escape), "nothing left: the key goes on")
        withExtendedLifetime(agente) {}
    }

    @Test func laCuentaCambiaMientrasViene() async throws {
        let (agente, link, conv) = try await montar(pausa: .milliseconds(400))
        defer { link.stop() }
        conv.ver(Self.adjuntos[0], de: Self.mensaje)
        let a = try #require(conv.visor.actual)
        let otra = Task { () -> FalloPasarela? in
            do throws(FalloPasarela) { _ = try await a.pedir { true }; return nil } catch { return error }
        }
        try await Task.sleep(for: .milliseconds(150))
        conv.olvidarCuenta()
        #expect(await otra.value == .sinConexion)
        try await Task.sleep(for: .milliseconds(500))
        #expect(conv.visor.cerrado && conv.visor.datos == nil)
        withExtendedLifetime(agente) {}
    }
}
