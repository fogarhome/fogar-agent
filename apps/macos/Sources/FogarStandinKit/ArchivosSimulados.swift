import CoreText
import FogarWire
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The files of the chat «Archivos de prueba», drawn or written here: one of each kind the app
/// shows, and those it cannot.
public struct ArchivoSimulado: Sendable {
    public let nombre: String
    public let mime: String
    public let datos: Data
    var ancho: Int?
    var alto: Int?

    /// By message: what it says and what it carries.
    public static func todos() -> [(texto: String, archivos: [ArchivoSimulado])] {
        [
            ("Las fotos", [imagen("salon.png", 1600, 900), imagen("pasillo.png", 900, 1600), imagen("plano-enorme.png", 7200, 5400),
                           imagen("demasiado-enorme.png", 6400, 6400)]),
            ("Los documentos", [pdf("informe.pdf", paginas: 12), .init(nombre: "roto.pdf", mime: "application/pdf", datos: Data("%PDF-1.7\nroto".utf8)),
                                pdf("con-clave.pdf", paginas: 2, clave: "fogar")]),
            ("Las notas", [texto("registro.txt", "text/plain", (1...12_000).map { "\($0). La lámpara del salón se encendió y se apagó." }.joined(separator: "\n")),
                           texto("compra.md", "text/markdown", "# Compra\n\n- **Leche**\n- <b>Huevos</b>\n- ![foto](https://fogar.example/foto.png)\n"),
                           texto("consumo.csv", "text/csv", "día;kWh\nlunes;4,2\nmartes;3,9\n"),
                           texto("casa.json", "application/json", #"{"salón": {"luz": true, "grados": 21.5}}"#)]),
            ("Y estos no se ven por dentro", [.init(nombre: "acta.docx", mime: "application/vnd.openxmlformats-officedocument.wordprocessingml.document", datos: Data([0x50, 0x4B, 3, 4])),
                                              .init(nombre: "antiguo.csv", mime: "text/csv", datos: Data([0x61, 0xF1, 0x6F])), // «año» in Latin-1
                                              texto("vacio.txt", "text/plain", "")]),
        ]
    }

    private static func texto(_ nombre: String, _ mime: String, _ t: String) -> Self { .init(nombre: nombre, mime: mime, datos: Data(t.utf8)) }

    /// Grey, with a grid and its corners marked: what is cut or stretched is seen.
    private static func imagen(_ nombre: String, _ w: Int, _ h: Int) -> Self {
        let d = NSMutableData()
        if let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) {
            c.setFillColor(gray: 0.85, alpha: 1)
            c.fill(CGRect(x: 0, y: 0, width: w, height: h))
            c.setFillColor(gray: 0.3, alpha: 1)
            let paso = min(w, h) / 9
            for x in stride(from: 0, to: w, by: paso) { c.fill(CGRect(x: x, y: 0, width: 3, height: h)) }
            for y in stride(from: 0, to: h, by: paso) { c.fill(CGRect(x: 0, y: y, width: w, height: 3)) }
            for x in [0, w - paso] { for y in [0, h - paso] { c.fillEllipse(in: CGRect(x: x, y: y, width: paso, height: paso)) } }
            if let i = c.makeImage(), let s = CGImageDestinationCreateWithData(d, UTType.png.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(s, i, nil)
                CGImageDestinationFinalize(s)
            }
        }
        return .init(nombre: nombre, mime: "image/png", datos: d as Data, ancho: w, alto: h)
    }

    /// Each page with its number and a link, which the app must not follow.
    private static func pdf(_ nombre: String, paginas: Int, clave: String? = nil) -> Self {
        let d = NSMutableData()
        let info = clave.map { [kCGPDFContextUserPassword: $0, kCGPDFContextOwnerPassword: $0] as CFDictionary }
        if let salida = CGDataConsumer(data: d), let c = CGContext(consumer: salida, mediaBox: nil, info) {
            let letra = CTFontCreateWithName("Helvetica" as CFString, 24, nil)
            for n in 1...paginas {
                c.beginPDFPage(nil)
                for (i, t) in ["Informe de la casa, página \(n) de \(paginas)", "Un enlace: fogar.example"].enumerated() {
                    let linea = NSAttributedString(string: t, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): letra])
                    c.textPosition = CGPoint(x: 72, y: 650 - 40 * i)
                    CTLineDraw(CTLineCreateWithAttributedString(linea), c)
                }
                if let u = URL(string: "https://fogar.example/") { c.setURL(u as CFURL, for: CGRect(x: 72, y: 605, width: 300, height: 30)) }
                c.endPDFPage()
            }
            c.closePDF()
        }
        return .init(nombre: nombre, mime: "application/pdf", datos: d as Data)
    }
}
