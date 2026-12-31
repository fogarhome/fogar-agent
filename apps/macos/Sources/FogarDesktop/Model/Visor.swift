import FogarWire
import Foundation
import Observation
import PDFKit

/// A file to look at and how to ask for its bytes, wherever in the chat it is.
struct ArchivoVisible: Identifiable {
    /// The most the agent brings (`MAX_FILE_BYTES`).
    nonisolated static let maxBytes = 6 << 20

    let id: String
    let nombre: String
    let mime: String
    /// As the gateway says; 0, not known.
    let bytes: Int
    /// The closure it is given: still wanted, once its turn comes.
    let pedir: (@escaping @MainActor () -> Bool) async throws(FalloPasarela) -> Data

    enum Clase { case imagen, pdf, texto }

    /// How it is seen inside; nil, it can only be saved.
    var clase: Clase? {
        if Adjuntar.imagenes.contains(mime) { return .imagen }
        if mime == "application/pdf" { return .pdf }
        return Adjuntar.textos.values.contains(mime) ? .texto : nil
    }
}

/// A file's name is a person's words: never in a log.
extension ArchivoVisible: CustomStringConvertible, CustomDebugStringConvertible {
    var description: String { "ArchivoVisible(\(bytes) B)" }
    var debugDescription: String { description }
}

/// What a file has inside, ready to be drawn.
enum ContenidoVisor {
    /// As large as it is drawn; `entera`: its own size in pixels, upright.
    case imagen(CGImage, entera: CGSize)
    /// Without links, and its forms only to be read.
    case pdf(PDFDocument)
    /// `cortado`: there is more, not shown.
    case texto(String, cortado: Bool)
    /// Nothing this app draws (Word, zip…), and not brought: it can be saved.
    case sinVista
}

/// Why a file is not seen: what happens and what can be done.
nonisolated enum FalloVisor: Error, Equatable {
    /// It did not come, and it may if asked again.
    case noLlega(FalloPasarela)
    case yaNoExiste
    case demasiadoGrande
    /// Few bytes that would take all the memory once decoded.
    case imagenEnorme
    case vacio
    case danado
    case conContrasena
    /// Not UTF-8.
    case codificacion

    init(_ f: FalloPasarela) {
        self = switch f {
        case .demasiado: .demasiadoGrande
        case .rechazado(404, "attachment_not_found"), .rechazado(404, "Conversation not found"): .yaNoExiste
        default: .noLlega(f)
        }
    }

    var reintentable: Bool {
        switch self {
        case .noLlega(.rechazado(401, _)), .noLlega(.rechazado(403, _)), .noLlega(.noVale): false
        case .noLlega: true
        default: false
        }
    }

    /// It is here, although it cannot be seen.
    var guardable: Bool { [.imagenEnorme, .danado, .conContrasena, .codificacion].contains(self) }

    var texto: String {
        switch self {
        case .noLlega(let f):
            switch f {
            case .rechazado(401, _), .rechazado(403, _): "Tu cuenta no tiene permiso para ver este archivo. Pídeselo a quien administra Fogar."
            case .sinProteger: "No se ha podido traer: Tailscale no reconoce el equipo de Fogar. Comprueba que está encendido en este Mac y prueba otra vez."
            case .noVale: "Fogar no puede traer este archivo."
            case .rechazado(429, _), .rechazado(503, "transfers_busy"), .ocupado: "Fogar está ocupado con otros archivos. Prueba dentro de un momento."
            // The gateway says the same of a file over its limit and of any other failure of OpenClaw's.
            case .rechazado(502, "orchestrator_error"): "Fogar no ha podido traerlo. Puede que sea demasiado grande. Prueba otra vez."
            case .rechazado: "Fogar no ha podido traerlo. Prueba otra vez."
            case .sinAgente, .sinConexion, .sinRespuesta, .ilegible, .demasiado: f.texto + " Prueba otra vez."
            }
        case .yaNoExiste: "Este archivo ya no existe. Si lo necesitas, pide que te lo envíen otra vez."
        case .demasiadoGrande: "Es demasiado grande: Fogar trae archivos de hasta \(Adjuntar.peso(ArchivoVisible.maxBytes))."
        case .imagenEnorme: "Es una imagen demasiado grande para verla aquí. Guárdala y ábrela con otra app."
        case .vacio: "El archivo está vacío."
        case .danado: "Está dañado o no es lo que dice su nombre. Puedes guardarlo y probar con otra app."
        case .conContrasena: "Este PDF tiene contraseña. Guárdalo y ábrelo con otra app para escribirla."
        case .codificacion: "Este texto no está guardado como UTF-8 y aquí no se leería bien. Guárdalo y ábrelo con otra app."
        }
    }
}

/// The viewer: some files, one of them open, and the only one in memory. Apart from
/// `Conversacion`, so a reply being written does not draw it again. Never on disk.
@Observable
final class Visor {
    enum Estado {
        case cerrado
        /// `tarda`: longer than usual, and it is said.
        case cargando(tarda: Bool)
        case listo(ContenidoVisor)
        case fallo(FalloVisor)
    }

    private(set) var archivos: [ArchivoVisible] = []
    private(set) var posicion = 0
    private(set) var estado = Estado.cerrado
    /// Why the last «Guardar» did not work.
    var aviso: String?
    /// The file on its way to where the person said.
    var guardando: String?

    /// The bytes of the open one, as they came.
    @ObservationIgnored private(set) var datos: Data?
    /// Bumped with each load and on closing: what an earlier one brings is dropped.
    @ObservationIgnored private var vez = 0
    @ObservationIgnored private var carga: Task<Void, Never>?
    @ObservationIgnored private var reloj: Task<Void, Never>?
    @ObservationIgnored private var afina: Task<Void, Never>?
    /// The room for an image, in pixels, until the screen says (`ajustar`).
    @ObservationIgnored private var hueco = CGSize(width: 2400, height: 1600)
    /// The longest side last asked for of the open image.
    @ObservationIgnored private var lado = 0
    @ObservationIgnored private let paciencia: Duration

    init(paciencia: Duration = .seconds(4)) { self.paciencia = paciencia }

    var actual: ArchivoVisible? { archivos.indices.contains(posicion) ? archivos[posicion] : nil }
    var haySiguiente: Bool { posicion + 1 < archivos.count }
    var hayAnterior: Bool { posicion > 0 }

    var puedeGuardar: Bool {
        switch estado {
        case .listo: true
        case .fallo(let f): f.guardable
        case .cerrado, .cargando: false
        }
    }

    func abrir(_ a: [ArchivoVisible], en i: Int) {
        guard a.indices.contains(i) else { return }
        (archivos, posicion) = (a, i)
        cargar()
    }

    func siguiente() { if haySiguiente { posicion += 1; cargar() } }
    func anterior() { if hayAnterior { posicion -= 1; cargar() } }
    func reintentar() { if case .fallo = estado { cargar() } }

    func cerrar() {
        guard actual != nil else { return } // closed already: nothing is drawn again
        soltar()
        (archivos, posicion, estado) = ([], 0, .cerrado)
    }

    /// The pixels an image has on screen, its zoom included: what was decoded for less is decoded
    /// again. Never smaller.
    func ajustar(a h: CGSize) {
        hueco = h
        guard afina == nil, let datos, case .listo(.imagen(_, let entera)) = estado else { return }
        let nuevo = ContenidoVisor.lado(entera, en: h)
        guard nuevo > lado else { return }
        lado = nuevo
        let esta = vez
        afina = Task { [weak self] in
            let i = await ContenidoVisor.imagen(datos, lado: nuevo)
            guard let self, vez == esta else { return }
            afina = nil
            if let i { estado = .listo(.imagen(i, entera: entera)) }
            ajustar(a: hueco) // zoomed further meanwhile
        }
    }

    private func soltar() {
        vez += 1
        for t in [carga, reloj, afina] { t?.cancel() }
        (carga, reloj, afina) = (nil, nil, nil)
        (datos, aviso, lado) = (nil, nil, 0)
    }

    private func cargar() {
        soltar()
        guard let a = actual else { return }
        guard a.bytes <= ArchivoVisible.maxBytes else { estado = .fallo(.demasiadoGrande); return }
        guard let clase = a.clase else { estado = .listo(.sinVista); return }
        estado = .cargando(tarda: false)
        let esta = vez
        carga = Task { [weak self] in await self?.traer(a, clase, esta) }
        reloj = Task { [weak self, paciencia] in
            guard (try? await Task.sleep(for: paciencia)) != nil, let self, vez == esta, case .cargando = estado else { return }
            estado = .cargando(tarda: true)
        }
    }

    private func traer(_ a: ArchivoVisible, _ clase: ArchivoVisible.Clase, _ esta: Int) async {
        let fin: Estado
        do throws(FalloVisor) {
            let d = try await bytes(a, esta)
            guard vez == esta else { return }
            guard !d.isEmpty else { throw .vacio }
            datos = d
            let h = hueco
            let c = try await ContenidoVisor.leer(d, clase, hueco: h)
            guard vez == esta else { return }
            if case .imagen(_, let entera) = c { lado = ContenidoVisor.lado(entera, en: h) }
            fin = .listo(c)
        } catch {
            guard vez == esta else { return }
            fin = .fallo(error)
        }
        estado = fin
        ajustar(a: hueco) // the screen may have grown meanwhile
    }

    /// The agent brings one at a time, and may not know yet that the one before was dropped.
    private func bytes(_ a: ArchivoVisible, _ esta: Int) async throws(FalloVisor) -> Data {
        var n = 0
        while true {
            do throws(FalloPasarela) {
                return try await a.pedir { [weak self] in self?.vez == esta }
            } catch {
                let ocupado = [.ocupado, .rechazado(429, codigo: "transfers_busy"), .rechazado(503, codigo: "transfers_busy")].contains(error)
                guard ocupado, n < 3, vez == esta, (try? await Task.sleep(for: .milliseconds(400 << n))) != nil else { throw FalloVisor(error) }
                n += 1
            }
        }
    }
}

/// What comes from outside is checked before it is drawn, off the main actor and in memory.
nonisolated extension ContenidoVisor {
    /// What is drawn of a text at most.
    static let maxTexto = 512 << 10

    @concurrent static func leer(_ d: Data, _ clase: ArchivoVisible.Clase, hueco: CGSize) async throws(FalloVisor) -> sending ContenidoVisor {
        switch clase {
        case .imagen:
            let (f, entera) = try Adjuntar.ajena(d)
            guard let i = Adjuntar.reducida(f, lado(entera, en: hueco)) else { throw .danado }
            return .imagen(i, entera: entera)
        case .pdf: return .pdf(try pdf(d))
        case .texto: return try texto(d)
        }
    }

    @concurrent static func imagen(_ d: Data, lado: Int) async -> CGImage? { Adjuntar.miniatura(d, lado: lado) }

    /// The longest side of an image of `entera` pixels once it fits in `hueco`; never made larger.
    static func lado(_ entera: CGSize, en hueco: CGSize) -> Int {
        let e = min(hueco.width / entera.width, hueco.height / entera.height, 1)
        return max(1, Int((max(entera.width, entera.height) * e).rounded(.up)))
    }

    private static func pdf(_ d: Data) throws(FalloVisor) -> sending PDFDocument {
        guard let doc = PDFDocument(data: d) else { throw .danado }
        guard !doc.isLocked else { throw .conContrasena }
        guard doc.pageCount > 0 else { throw .danado }
        for i in 0..<doc.pageCount {
            // The file says how many there are: closing it ends this too.
            guard !Task.isCancelled else { throw .danado }
            autoreleasepool {
                guard let p = doc.page(at: i) else { return }
                for a in p.annotations {
                    if a.type == "Link" { p.removeAnnotation(a); continue }
                    // What a form was filled in with is still seen.
                    a.action = nil
                    a.isReadOnly = true
                }
            }
        }
        return doc
    }

    private static func texto(_ d: Data) throws(FalloVisor) -> ContenidoVisor {
        guard var s = String(data: d, encoding: .utf8) else { throw .codificacion }
        let cortado = d.count > maxTexto
        if cortado {
            var fin = d.startIndex + maxTexto
            while d[fin] & 0xC0 == 0x80 { fin -= 1 } // never half a character
            s = String(decoding: d[..<fin], as: UTF8.self)
        }
        if s.unicodeScalars.first == "\u{FEFF}" { s.unicodeScalars.removeFirst() }
        return .texto(s, cortado: cortado)
    }
}
