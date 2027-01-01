import AppKit
import FogarWire
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// What a message may carry (`attachment_limits` of `/auth/me`, gateway 5.42).
nonisolated struct LimitesAdjuntos: Decodable, Equatable, Sendable {
    let image_bytes: Int
    let image_side: Int
    let pdf_bytes: Int
    let text_bytes: Int
    let count: Int
    let total_bytes: Int
}

extension LimitesAdjuntos {
    private enum CodingKeys: String, CodingKey { case image_bytes, image_side, pdf_bytes, text_bytes, count, total_bytes }

    /// The gateway's, never beyond what a message can carry through the agent (9 MiB in base64,
    /// 8 files): a number out of place neither fills the memory nor overflows.
    nonisolated init(from d: any Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        func n(_ k: CodingKeys, _ tope: Int) throws -> Int { min(max(try c.decode(Int.self, forKey: k), 0), tope) }
        let bytes = 13 << 19
        self.init(image_bytes: try n(.image_bytes, bytes), image_side: try n(.image_side, 4096), pdf_bytes: try n(.pdf_bytes, bytes),
                  text_bytes: try n(.text_bytes, bytes), count: try n(.count, 8), total_bytes: try n(.total_bytes, bytes))
    }
}

/// Something chosen, dropped or pasted, not read yet.
nonisolated enum OrigenAdjunto: Sendable {
    case archivo(URL)
    /// An image with no file: a capture, or one copied from a page.
    case imagen(Data)

    /// The files, or else the image, that `p` holds.
    static func de(_ p: NSPasteboard) -> [OrigenAdjunto] {
        let urls = p.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty { return urls.map(OrigenAdjunto.archivo) }
        return (p.data(forType: .png) ?? p.data(forType: .tiff)).map { [.imagen($0)] } ?? []
    }

    var nombre: String {
        switch self {
        case .archivo(let u): u.lastPathComponent
        case .imagen: "Captura.jpg"
        }
    }
}

/// A file in the box, as it will be sent. Memory only, never logged: neither the bytes nor the name.
nonisolated struct Adjunto: Identifiable, Sendable {
    /// Ready to go: a photo made small, anything else as it was.
    struct Listo: Sendable {
        let nombre: String
        let mime: String
        let datos: Data
        var miniatura: CGImage?
        /// It goes, but Fogar may not see it.
        var duda: String?
    }

    enum Estado: Sendable {
        case preparando
        case listo(Listo)
        /// Why it cannot go. It stays until the person takes it away.
        case no(String)
    }

    let id = UUID()
    let nombre: String
    var estado = Estado.preparando

    var listo: Listo? { if case .listo(let l) = estado { l } else { nil } }
}

/// What the gateway says of the files it does not take.
nonisolated struct RechazoAdjuntos {
    var code: String?
    var limit: String?
    var max: Int?
    var index: Int?

    init(_ datos: Data) {
        let d = (try? JSONSerialization.jsonObject(with: datos) as? [String: Any])?["detail"]
        let o = d as? [String: Any]
        code = d as? String ?? o?["code"] as? String
        limit = o?["limit"] as? String
        max = o?["max"] as? Int
        index = o?["index"] as? Int
    }
}

nonisolated enum Adjuntar {
    /// What each one cannot be sent for: its own reason, or being one too many.
    static func problemas(_ a: [Adjunto], _ l: LimitesAdjuntos) -> [UUID: String] {
        var total = 0
        var r: [UUID: String] = [:]
        for (i, x) in a.enumerated() {
            if case .no(let por) = x.estado { r[x.id] = por; continue }
            total += x.listo?.datos.count ?? 0
            if i >= l.count {
                r[x.id] = "Como mucho, \(l.count) por mensaje. Quítalo para enviar"
            } else if total > l.total_bytes {
                r[x.id] = "Entre todos, el máximo son \(peso(l.total_bytes)). Quítalo para enviar"
            }
        }
        return r
    }

    static func peso(_ n: Int) -> String {
        if n < 1 << 20 { return "\(max(1, Int((Double(n) / 1024).rounded()))) KB" }
        return (Double(n) / Double(1 << 20)).formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "es_ES"))) + " MB"
    }

    static let textos = ["txt": "text/plain", "md": "text/markdown", "csv": "text/csv", "json": "application/json"]
    static let tipos: [UTType] = [.image, .pdf] + textos.keys.compactMap { UTType(filenameExtension: $0) }

    /// Reads it, off the main actor. Never more than what may be sent, except a photo, which is
    /// made small.
    @concurrent static func preparar(_ o: OrigenAdjunto, _ l: LimitesAdjuntos) async -> Adjunto.Estado {
        let noSeLee = Adjunto.Estado.no("No se puede leer. Quítalo para enviar")
        // More than any camera's or panorama: only decoding it could take all the memory.
        let enorme = Adjunto.Estado.no("Es una imagen demasiado grande. Quítala para enviar")
        let topeFoto = 120_000_000
        switch o {
        case .imagen(let d):
            guard let f = CGImageSourceCreateWithData(d as CFData, nil) else { return noSeLee }
            guard let n = pixeles(f) else { return noSeLee }
            guard n <= topeFoto else { return enorme }
            guard let i = foto(f, l) else { return noSeLee }
            return .listo(listo(i, nombre: o.nombre))
        case .archivo(let u):
            guard let v = try? u.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey]),
                  v.isRegularFile == true, let bytes = v.fileSize else { return noSeLee }
            if v.contentType?.conforms(to: .image) == true, let f = CGImageSourceCreateWithURL(u as CFURL, nil), CGImageSourceGetCount(f) > 0 {
                guard let n = pixeles(f) else { return noSeLee }
                guard n <= topeFoto else { return enorme }
                guard let i = foto(f, l) else { return noSeLee }
                return .listo(listo(i, nombre: u.deletingPathExtension().lastPathComponent + ".jpg"))
            }
            let pdf = v.contentType?.conforms(to: .pdf) == true
            guard let mime = pdf ? "application/pdf" : textos[u.pathExtension.lowercased()] else {
                return .no("Fogar no lee este tipo de archivo. Si puedes, guárdalo como PDF")
            }
            let tope = pdf ? l.pdf_bytes : l.text_bytes
            guard bytes <= tope else { return .no("\(peso(bytes)): el máximo son \(peso(tope)). Quítalo para enviar") }
            guard bytes > 0 else { return .no("Está vacío. Quítalo para enviar") }
            guard let d = try? Data(contentsOf: u), !d.isEmpty, d.count <= tope else { return noSeLee }
            var a = Adjunto.Listo(nombre: u.lastPathComponent, mime: mime, datos: d)
            if pdf {
                guard let doc = PDFDocument(data: d), !doc.isLocked else { return .no("Está protegido o dañado. Quítalo para enviar") }
                // A scan has no text, and Fogar reads a PDF by its text.
                if !(0..<min(doc.pageCount, 20)).contains(where: { doc.page(at: $0)?.string?.contains(where: \.isLetter) == true }) {
                    a.duda = "Sin texto: puede que Fogar no lo vea"
                }
            } else if String(data: d, encoding: .utf8) == nil {
                return .no("No está guardado como UTF-8. Quítalo para enviar")
            }
            return .listo(a)
        }
    }

    private static func listo(_ f: (Data, CGImage), nombre: String) -> Adjunto.Listo {
        Adjunto.Listo(nombre: nombre, mime: "image/jpeg", datos: f.0, miniatura: f.1)
    }

    /// Upright, on white, without the original's metadata (where it was taken), and under the
    /// limit; with its thumbnail.
    private static func foto(_ f: CGImageSource, _ l: LimitesAdjuntos) -> (Data, CGImage)? {
        var lado = l.image_side
        while lado >= 200 {
            guard let i = reducida(f, lado), let plana = sobreBlanco(i) else { return nil }
            for calidad in [0.85, 0.7, 0.55, 0.4] {
                guard let d = jpeg(plana, calidad) else { return nil }
                if d.count <= l.image_bytes { return miniatura(d, lado: 72).map { (d, $0) } }
            }
            lado = lado * 3 / 4
        }
        return nil
    }

    private static func medidas(_ f: CGImageSource) -> (w: Int, h: Int, tumbada: Bool)? {
        guard let p = CGImageSourceCopyPropertiesAtIndex(f, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int, w > 0, h > 0 else { return nil }
        return (w, h, (p[kCGImagePropertyOrientation] as? Int ?? 1) > 4)
    }

    private static func pixeles(_ f: CGImageSource) -> Int? {
        guard let (w, h, _) = medidas(f) else { return nil }
        let (n, mucho) = w.multipliedReportingOverflow(by: h)
        return mucho ? .max : n
    }

    static func reducida(_ f: CGImageSource, _ lado: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(f, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true, // decoded here, not when it is drawn
            kCGImageSourceThumbnailMaxPixelSize: lado,
        ] as CFDictionary)
    }

    static let imagenes = ["image/jpeg", "image/png", "image/webp"]

    /// An image of the gateway's: only what it may be, whatever it says it is. With its size, upright.
    static func ajena(_ d: Data) throws(FalloVisor) -> (CGImageSource, entera: CGSize) {
        guard let f = CGImageSourceCreateWithData(d as CFData, nil), let tipo = CGImageSourceGetType(f) as String?,
              [UTType.jpeg, .png, .webP].map(\.identifier).contains(tipo), let m = medidas(f), let n = pixeles(f) else { throw .danado }
        guard n <= 40_000_000 else { throw .imagenEnorme }
        return (f, m.tumbada ? CGSize(width: m.h, height: m.w) : CGSize(width: m.w, height: m.h))
    }

    /// ImageIO draws what there is of a cut image, and calls it complete: its end has to be here.
    static func acaba(_ d: Data, _ f: CGImageSource) -> Bool {
        switch CGImageSourceGetType(f) as String? {
        case UTType.png.identifier: return d.range(of: Data("IEND".utf8), options: .backwards) != nil
        case UTType.jpeg.identifier:
            // Its headers may carry another whole one, its thumbnail: they are gone through up to the image.
            var i = d.startIndex + 2
            while i + 4 <= d.endIndex, d[i] == 0xFF, d[i + 1] != 0xDA {
                i += d[i + 1] == 0xFF ? 1 : 2 + Int(d[i + 2]) << 8 + Int(d[i + 3])
            }
            return i < d.endIndex && d.range(of: Data([0xFF, 0xD9]), in: i..<d.endIndex) != nil
        default: // WebP says its length, after its first four bytes
            let largo = d.dropFirst(4).prefix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
            return largo + 8 <= d.count
        }
    }

    /// Never decoded larger than it is shown.
    static func miniatura(_ d: Data, lado: Int) -> CGImage? { (try? ajena(d)).flatMap { reducida($0.0, lado) } }

    /// For the chat, at twice the points it may take: 220, and 320 in a reply.
    @concurrent static func pequena(_ d: Data, lado: Int = 440) async -> CGImage? { miniatura(d, lado: lado) }

    /// A name from the gateway, as a file's: never a path, nor hidden, nor one that opens as
    /// something else than what it says it is.
    static func nombreArchivo(_ s: String, mime: String) -> String {
        var limpio = String.UnicodeScalarView()
        // Nor one read as another: marks that turn the text round, line breaks, NUL.
        let visibles = s.unicodeScalars.filter {
            !$0.properties.isBidiControl && ![.control, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
        }
        limpio.append(contentsOf: visibles.map { "/:".unicodeScalars.contains($0) ? "-" : $0 }.drop { $0 == "." })
        let t = limpio.isEmpty ? "Archivo" : String(limpio)
        let suyas = ["image/jpeg": ["jpg", "jpeg"], "image/png": ["png"], "image/webp": ["webp"], "application/pdf": ["pdf"],
                     "text/plain": ["txt"], "text/markdown": ["md"], "text/csv": ["csv"], "application/json": ["json"]][mime]
        guard let suyas, !suyas.contains((t as NSString).pathExtension.lowercased()) else { return corto(t) }
        return corto("\(t).\(suyas[0])")
    }

    /// No disk takes more than 255 bytes: it loses the end of its name, not of what it is, with
    /// room for a number.
    private static func corto(_ s: String) -> String {
        guard s.utf8.count > 240 else { return s }
        let ext = (s as NSString).pathExtension
        let cola = (1...20).contains(ext.utf8.count) ? ".\(ext)" : ""
        var base = s.dropLast(cola.count)
        while base.utf8.count + cola.utf8.count > 240 { base.removeLast() }
        return base + cola
    }

    private static func sobreBlanco(_ i: CGImage) -> CGImage? {
        guard let s = CGColorSpace(name: CGColorSpace.sRGB),
              let c = CGContext(data: nil, width: i.width, height: i.height, bitsPerComponent: 8, bytesPerRow: 0, space: s,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let r = CGRect(x: 0, y: 0, width: i.width, height: i.height)
        c.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        c.fill(r)
        c.draw(i, in: r)
        return c.makeImage()
    }

    private static func jpeg(_ i: CGImage, _ calidad: Double) -> Data? {
        let d = NSMutableData()
        guard let s = CGImageDestinationCreateWithData(d, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(s, i, [kCGImageDestinationLossyCompressionQuality: calidad] as CFDictionary)
        return CGImageDestinationFinalize(s) ? d as Data : nil
    }

    /// The body of the message, off the main actor: up to 8 MiB of base64.
    @concurrent static func cuerpo(_ texto: String, _ a: [Adjunto.Listo], ya: Bool) async -> Data? {
        var c: [String: Any] = ["attachments": a.map { ["name": $0.nombre, "mime": $0.mime, "data": $0.datos.base64EncodedString()] }]
        if !texto.isEmpty { c["text"] = texto }
        if ya { c["interrupt"] = true }
        return try? JSONSerialization.data(withJSONObject: c, options: .withoutEscapingSlashes)
    }

    /// Saved where the person says, marked as come from outside before it is there: macOS checks it
    /// before opening it.
    @concurrent static func guardar(_ d: Data, en destino: URL) async throws {
        try marcado(d, para: destino.deletingLastPathComponent()) { u in
            guard rename(u.path, destino.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        }
    }

    /// The same in a folder where nobody was asked about each name: over nothing, whatever is
    /// there; it takes the next free one, as the Finder's («informe 2.pdf»).
    @concurrent static func guardar(_ d: Data, como nombre: String, enCarpeta dir: URL) async throws {
        let ext = (nombre as NSString).pathExtension
        try marcado(d, para: dir) { u in
            for n in 1..<1000 {
                let suyo = n == 1 ? nombre : ext.isEmpty ? "\(nombre) \(n)" : "\((nombre as NSString).deletingPathExtension) \(n).\(ext)"
                let v = dir.appendingPathComponent(suyo)
                if renamex_np(u.path, v.path, UInt32(RENAME_EXCL)) == 0 { return }
                guard errno != EEXIST else { continue }
                // Not every volume knows how (a pen drive, a network one).
                guard errno == ENOTSUP || errno == EINVAL else { throw CocoaError(.fileWriteUnknown) }
                do { return try FileManager.default.moveItem(at: u, to: v) } catch CocoaError.fileWriteFileExists { continue }
            }
            throw CocoaError(.fileWriteFileExists)
        }
    }

    /// Written apart, on the same volume, and marked; `poner` takes it to its place.
    private static func marcado(_ d: Data, para sitio: URL, _ poner: (URL) throws -> Void) throws {
        // The system's place for this.
        let dir = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: sitio, create: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var u = dir.appendingPathComponent("archivo")
        try d.write(to: u)
        var v = URLResourceValues()
        v.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
                                  kLSQuarantineAgentNameKey as String: "Fogar"]
        try u.setResourceValues(v)
        try poner(u)
    }
}

extension WireMessage {
    /// Its text or, without any, the names of its files.
    nonisolated var enUnaLinea: String { text.isEmpty ? attachments.map(\.name).joined(separator: ", ") : text }
}

extension WireTurn {
    /// Something to copy or to hear: a reply may be only its files.
    nonisolated var conTexto: Bool { reply.contains { !$0.isWhitespace } }
}
