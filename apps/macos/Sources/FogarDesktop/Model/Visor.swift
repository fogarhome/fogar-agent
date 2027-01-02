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
    /// Already in the app (a file in the box): nothing brings it, so the agent's limit is not its own.
    var local = false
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

extension ArchivoVisible {
    /// The agent does not bring it: neither seen nor saved.
    var noCabe: Bool { !local && bytes > Self.maxBytes }

    /// Its bytes. The agent brings one at a time, and may not know yet that the one before was
    /// dropped; the gateway, a few. A turn that is not here yet is no failure: it is asked for again.
    func traer(_ sigue: @escaping @MainActor () -> Bool) async throws(FalloPasarela) -> Data {
        var n = 0
        while true {
            do throws(FalloPasarela) {
                return try await pedir(sigue)
            } catch {
                let pausa: Duration? = switch error {
                case .ocupado: .milliseconds(400 << n)
                // Its `Retry-After` does not come through the agent.
                case .rechazado(429, "too_many_transfers"), .rechazado(503, "transfers_busy"): .seconds(1 << n)
                default: nil
                }
                guard let pausa, n < 3, sigue(), (try? await Task.sleep(for: pausa)) != nil else { throw error }
                n += 1
            }
        }
    }
}

/// A file as the chat shows it, a person's or one Fogar left in a reply: which one it is, what is
/// said of it and how it is asked for.
nonisolated struct ArchivoHilo: Identifiable, Equatable {
    struct Sitio: Equatable { let chat, mensaje: String; let indice: UInt32 }

    /// The account's, the chat's and the message's: the same index in two messages is two files.
    let id: String
    /// nil: it cannot be asked for (yet).
    let sitio: Sitio?
    let nombre: String
    let mime: String
    /// 0, not known.
    let bytes: Int
    var ancho: UInt32?
    var alto: UInt32?
    /// Fogar left it, and why it cannot be had.
    var deFogar = false
    var fallo: FalloVisor?

    /// One that this app draws (not an SVG, which is a document).
    var esImagen: Bool { Adjuntar.imagenes.contains(mime) }
    var cabe: Bool { bytes <= ArchivoVisible.maxBytes }
}

/// Like `ArchivoVisible`, never in a log.
nonisolated extension ArchivoHilo: CustomStringConvertible, CustomDebugStringConvertible {
    var description: String { "ArchivoHilo(\(bytes) B)" }
    var debugDescription: String { description }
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
    /// A CSV, its columns lined up with spaces.
    case tabla(String, cortado: Bool)
    /// Nothing this app draws (Word, zip…), and not brought: it can be saved.
    case sinVista
}

/// Why a file is not seen: what happens and what can be done.
nonisolated enum FalloVisor: Error, Equatable {
    /// It did not come, and it may if asked again.
    case noLlega(FalloPasarela)
    case yaNoExiste
    /// A reply's: OpenClaw no longer has it.
    case borrado
    case caducado
    /// OpenClaw does not let it out.
    case noPermitido
    /// Fogar meant to send it and could not.
    case noEntregado
    /// OpenClaw is still keeping it.
    case llegando
    case demasiadoGrande
    /// Few bytes that would take all the memory once decoded.
    case imagenEnorme
    case vacio
    case danado
    case conContrasena
    /// Not UTF-8.
    case codificacion

    /// The gateway says why in `detail` (its client-protocol.md, «Si un archivo no se puede ver»).
    init(_ f: FalloPasarela) {
        self = switch f {
        case .demasiado, .rechazado(413, "attachment_too_large"): .demasiadoGrande
        case .rechazado(404, "attachment_not_found"), .rechazado(404, "Conversation not found"): .yaNoExiste
        case .rechazado(404, "attachment_not_delivered"): .noEntregado
        case .rechazado(410, "attachment_deleted"): .borrado
        case .rechazado(410, "attachment_expired"): .caducado
        case .rechazado(422, "attachment_not_allowed"): .noPermitido
        case .rechazado(409, "attachment_pending"): .llegando
        default: .noLlega(f)
        }
    }

    /// Why a reply's file is not there (`error` of its `WireReplyFile`). One this app does not know
    /// did not come either.
    init(codigo: String) {
        self = switch codigo {
        case "attachment_pending": .llegando
        case "attachment_not_found": .yaNoExiste
        case "attachment_deleted": .borrado
        case "attachment_expired": .caducado
        case "attachment_too_large": .demasiadoGrande
        case "attachment_not_allowed": .noPermitido
        case "orchestrator_unavailable": .noLlega(.rechazado(503, codigo: codigo))
        default: .noEntregado
        }
    }

    /// Said in the row of a file of Fogar's, where there is nothing to press: what comes, comes alone.
    var enFila: String {
        switch self {
        case .llegando: "Todavía no ha llegado. Aparecerá aquí solo."
        case .yaNoExiste: "Este archivo ya no está disponible. Pídele a Fogar que lo haga otra vez."
        case .demasiadoGrande: "Pesa demasiado: aquí solo se abren y se guardan archivos de hasta \(Adjuntar.peso(ArchivoVisible.maxBytes)). Pídele a Fogar uno más pequeño."
        case .noLlega(.rechazado(503, _)): "Fogar no puede traerlo ahora. Abre otro chat y vuelve a este para que lo mire de nuevo."
        default: "\(texto.titulo). \(texto.detalle)"
        }
    }

    var reintentable: Bool {
        switch self {
        case .noLlega(.rechazado(401, _)), .noLlega(.rechazado(403, _)), .noLlega(.noVale): false
        case .noLlega, .llegando: true
        default: false
        }
    }

    /// It is here, although it cannot be seen.
    var guardable: Bool { [.imagenEnorme, .vacio, .danado, .conContrasena, .codificacion].contains(self) }

    /// Something went wrong, not just said: it carries the mark.
    var malo: Bool {
        switch self {
        case .noLlega, .danado, .noEntregado: true
        default: false
        }
    }

    var texto: (titulo: String, detalle: String) {
        switch self {
        case .noLlega(let f):
            switch f {
            case .rechazado(401, _), .rechazado(403, _): ("No puedes ver este archivo", "Tu cuenta no tiene permiso. Pídeselo a quien administra Fogar.")
            case .sinProteger: ("No se ha podido traer", "Tailscale no reconoce el equipo de Fogar. Comprueba que está encendido en este Mac y prueba otra vez.")
            case .noVale: ("Fogar no puede traer este archivo", "Pídele otra copia en el chat.")
            case .rechazado(429, _), .rechazado(503, "transfers_busy"), .ocupado: ("Fogar está ocupado con otros archivos", "Prueba dentro de un momento.")
            case .rechazado(503, _): ("Fogar no puede traer el archivo ahora", "Espera unos segundos y prueba otra vez.")
            case .rechazado: ("No se ha podido abrir el archivo", "Fogar ha tenido un problema al traerlo. Prueba otra vez y, si sigue igual, inténtalo más tarde.")
            case .sinAgente, .sinConexion, .sinRespuesta, .ilegible, .demasiado: ("No se ha podido abrir el archivo", f.texto + " Prueba otra vez.")
            }
        case .yaNoExiste: ("Este archivo ya no está disponible", "Si lo tienes en el Mac, vuelve a adjuntarlo; si lo hizo Fogar, pídeselo otra vez.")
        case .borrado: ("Este archivo se ha borrado", "Pídele a Fogar que lo haga otra vez.")
        case .caducado: ("Este archivo ha caducado", "Pídele a Fogar que lo haga otra vez.")
        case .noPermitido: ("OpenClaw no permite este archivo", "Puedes probar a pedírselo a Fogar en otro formato.")
        case .noEntregado: ("El archivo no ha llegado", "Pídeselo otra vez a Fogar.")
        case .llegando: ("El archivo todavía no ha llegado", "Espera unos segundos y prueba otra vez.")
        case .demasiadoGrande: ("Pesa demasiado para verlo aquí", "Solo se abren y se guardan archivos de hasta \(Adjuntar.peso(ArchivoVisible.maxBytes)). Si lo tienes en el Mac, ábrelo desde ahí; si lo hizo Fogar, pídele uno más pequeño.")
        case .imagenEnorme: ("Esta imagen tiene demasiados píxeles para verla aquí", "Guárdala y ábrela con otra app.")
        case .vacio: ("Este archivo está vacío", "No tiene nada dentro. Pide otra copia si no debería ser así.")
        case .danado: ("No se puede leer este archivo", "Está dañado o no es lo que dice su nombre. Guárdalo y prueba con otra app, o pide otra copia.")
        case .conContrasena: ("Este PDF tiene contraseña", "Aquí no se puede abrir. Guárdalo y ábrelo con Vista Previa, que te la pedirá.")
        case .codificacion: ("Este texto no se leería bien aquí", "Usa una codificación de texto que Fogar no sabe leer. Guárdalo y ábrelo con otra app.")
        }
    }
}

/// The viewer: some files and one of them open. A document goes beside the chat and an image over
/// the window; the document that was open waits under it (`debajo`), and nothing else is kept in
/// memory. Apart from `Conversacion`, so a reply being written does not draw it again. Never on disk.
@Observable
final class Visor {
    enum Estado {
        case cerrado
        /// `tarda`: longer than usual, and it is said.
        case cargando(tarda: Bool)
        case listo(ContenidoVisor)
        case fallo(FalloVisor)
    }

    /// Some files, the one seen and how it goes: all a screen needs.
    struct Abierto {
        var archivos: [ArchivoVisible]
        var posicion: Int
        var estado = Estado.cerrado
        /// The one the person pressed: the focus goes back to it.
        let partida: String

        var actual: ArchivoVisible { archivos[posicion] }
        var esImagen: Bool { actual.clase == .imagen }
        var haySiguiente: Bool { posicion + 1 < archivos.count }
        var hayAnterior: Bool { posicion > 0 }

        var puedeGuardar: Bool {
            switch estado {
            case .listo: true
            case .fallo(let f): f.guardable
            case .cerrado, .cargando: false
            }
        }

        /// It is drawn: it has a size.
        var seVe: Bool {
            switch estado {
            case .listo(.sinVista), .cerrado, .cargando, .fallo: false
            case .listo: true
            }
        }
        var seBusca: Bool { seVe && !esImagen }
        /// Which of them, if there are more.
        var cual: String { archivos.count > 1 ? " · archivo \(posicion + 1) de \(archivos.count)" : "" }
        var cortado: Bool {
            switch estado {
            case .listo(.texto(_, cortado: true)), .listo(.tabla(_, cortado: true)): true
            default: false
            }
        }
    }

    private(set) var abierto: Abierto?
    /// The document under the image, as it was, with its bytes.
    private(set) var debajo: Abierto?
    @ObservationIgnored private var datosDebajo: Data?
    /// Closed by the person: who takes the focus now. A new value each time.
    private(set) var vuelta: Vuelta?
    struct Vuelta: Equatable { let id: String; let vez: Int }

    /// What the panel beside the chat shows, also under an image.
    var documento: Abierto? { debajo ?? (abierto?.esImagen == false ? abierto : nil) }
    var imagen: Abierto? { abierto?.esImagen == true ? abierto : nil }

    /// This file is on screen, under an image too.
    func seMira(_ id: String) -> Bool { abierto?.actual.id == id || debajo?.actual.id == id }

    var archivos: [ArchivoVisible] { abierto?.archivos ?? [] }
    var posicion: Int { abierto?.posicion ?? 0 }
    var estado: Estado { abierto?.estado ?? .cerrado }
    /// Why the last «Guardar» did not work.
    var aviso: String?
    /// The file on its way to where the person said.
    var guardando: String?

    /// The page, the size and the search of each one.
    @ObservationIgnored let mandoDocumento = MandoArchivo()
    @ObservationIgnored let mandoImagen = MandoArchivo()
    var mando: MandoArchivo { imagen == nil ? mandoDocumento : mandoImagen }
    /// The keyboard is in it.
    var conFoco = false
    /// The file just opened wants the keyboard, wherever it was.
    @ObservationIgnored var tomaFoco = false
    /// About to take or give back the chat's room, for the file of this id: the thread holds its place.
    @ObservationIgnored var alMover: ((String?) -> Void)?

    /// The bytes of the open one, as they came.
    @ObservationIgnored private(set) var datos: Data?
    /// Bumped with each load and on closing: what an earlier one brings is dropped.
    @ObservationIgnored private var vez = 0
    @ObservationIgnored private var carga: Task<Void, Never>?
    @ObservationIgnored private var reloj: Task<Void, Never>?
    @ObservationIgnored private var afina: Task<Void, Never>?
    /// The room for an image, in pixels, until the screen says (`ajustar`).
    @ObservationIgnored private var hueco = huecoInicial
    private static let huecoInicial = CGSize(width: 2400, height: 1600)
    /// The longest side last asked for of the open image.
    @ObservationIgnored private var lado = 0
    @ObservationIgnored private let paciencia: Duration

    init(paciencia: Duration = .seconds(4)) { self.paciencia = paciencia }

    var actual: ArchivoVisible? { abierto?.actual }
    var haySiguiente: Bool { abierto?.haySiguiente ?? false }
    var hayAnterior: Bool { abierto?.hayAnterior ?? false }
    var puedeGuardar: Bool { abierto?.puedeGuardar ?? false }

    func abrir(_ a: [ArchivoVisible], en i: Int) {
        guard a.indices.contains(i) else { return }
        ir(Abierto(archivos: a, posicion: i, partida: a[i].id))
    }

    func siguiente() { pasar(1) }
    func anterior() { pasar(-1) }
    func reintentar() { if case .fallo = estado { cargar() } }

    private func pasar(_ n: Int) {
        guard var a = abierto, a.archivos.indices.contains(a.posicion + n) else { return }
        a.posicion += n
        ir(a)
    }

    private func ir(_ a: Abierto) {
        if documento == nil, !a.esImagen { alMover?(a.actual.id) }
        if a.esImagen, let doc = abierto, !doc.esImagen {
            (debajo, datosDebajo) = (doc, datos)
        } else if !a.esImagen {
            (debajo, datosDebajo) = (nil, nil)
        }
        (a.esImagen ? mandoImagen : mandoDocumento).vaciar()
        abierto = a
        tomaFoco = true
        cargar()
    }

    /// Everything goes: another chat, another account.
    func cerrar() {
        guard abierto != nil else { return } // closed already: nothing is drawn again
        soltar()
        for m in [mandoDocumento, mandoImagen] { m.vaciar() }
        (abierto, debajo, datosDebajo) = (nil, nil, nil)
        if conFoco { conFoco = false }
    }

    /// The person closes what they look at: an image gives way to the document under it.
    func quitar() {
        guard let a = abierto else { return }
        if let doc = debajo, a.esImagen {
            soltar()
            mandoImagen.vaciar()
            (abierto, datos, debajo, datosDebajo) = (doc, datosDebajo, nil, nil)
            if case .cargando = doc.estado { cargar() } // it was dropped for the image
            mandoDocumento.lienzo?.enfocar()
            return
        }
        if !a.esImagen { alMover?(a.partida) }
        cerrar()
        vuelta = Vuelta(id: a.partida, vez: (vuelta?.vez ?? 0) + 1)
    }

    /// One of the files is no longer there to be seen (taken out of the box).
    func olvidar(_ id: String) {
        func sin(_ a: Abierto?) -> Abierto? {
            guard var a, let i = a.archivos.firstIndex(where: { $0.id == id }), i != a.posicion else { return a }
            a.archivos.remove(at: i)
            if i < a.posicion { a.posicion -= 1 }
            return a
        }
        guard archivos.contains(where: { $0.id == id }) || debajo?.archivos.contains(where: { $0.id == id }) == true else { return }
        if debajo?.actual.id == id {
            alMover?(nil)
            (debajo, datosDebajo) = (nil, nil)
            mandoDocumento.vaciar()
        }
        if actual?.id == id { quitar() }
        (abierto, debajo) = (sin(abierto), sin(debajo))
    }

    /// The reply of the open file has other files now (one on its way came): it stays, with them.
    func renovar(_ a: [ArchivoVisible]) {
        func con(_ x: Abierto?) -> Abierto? {
            guard var x, x.archivos.map(\.id) != a.map(\.id), let i = a.firstIndex(where: { $0.id == x.actual.id }) else { return nil }
            (x.archivos, x.posicion) = (a, i)
            return x
        }
        if let x = con(abierto) { abierto = x }
        if let x = con(debajo) { debajo = x }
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
            if let i { abierto?.estado = .listo(.imagen(i, entera: entera)) }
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
        hueco = Self.huecoInicial // the one before may have been enlarged
        guard let a = actual else { return }
        guard !a.noCabe else { abierto?.estado = .fallo(.demasiadoGrande); return }
        guard let clase = a.clase else { abierto?.estado = .listo(.sinVista); return }
        abierto?.estado = .cargando(tarda: false)
        let esta = vez
        carga = Task { [weak self] in await self?.traer(a, clase, esta) }
        reloj = Task { [weak self, paciencia] in
            guard (try? await Task.sleep(for: paciencia)) != nil, let self, vez == esta, case .cargando = estado else { return }
            abierto?.estado = .cargando(tarda: true)
        }
    }

    private func traer(_ a: ArchivoVisible, _ clase: ArchivoVisible.Clase, _ esta: Int) async {
        let fin: Estado
        do throws(FalloVisor) {
            let d: Data
            do throws(FalloPasarela) { d = try await a.traer { [weak self] in self?.vez == esta } } catch { throw FalloVisor(error) }
            guard vez == esta else { return }
            datos = d
            guard !d.isEmpty else { throw .vacio }
            let h = hueco
            let c = try await ContenidoVisor.leer(d, clase, hueco: h, csv: a.mime == "text/csv")
            guard vez == esta else { return }
            if case .imagen(_, let entera) = c { lado = ContenidoVisor.lado(entera, en: h) }
            fin = .listo(c)
        } catch {
            guard vez == esta else { return }
            fin = .fallo(error)
        }
        abierto?.estado = fin
        ajustar(a: hueco) // the screen may have grown meanwhile
    }
}

/// What comes from outside is checked before it is drawn, off the main actor and in memory.
nonisolated extension ContenidoVisor {
    /// What is drawn of a text at most.
    static let maxTexto = 512 << 10

    @concurrent static func leer(_ d: Data, _ clase: ArchivoVisible.Clase, hueco: CGSize, csv: Bool = false) async throws(FalloVisor) -> sending ContenidoVisor {
        switch clase {
        case .imagen:
            let (f, entera) = try Adjuntar.ajena(d)
            guard Adjuntar.acaba(d, f), let i = Adjuntar.reducida(f, lado(entera, en: hueco)) else { throw .danado }
            return .imagen(i, entera: entera)
        case .pdf: return .pdf(try pdf(d))
        case .texto:
            let t = try texto(d)
            guard csv, case .texto(let s, let cortado) = t, let c = TablaCSV.columnas(s, cortado: cortado) else { return t }
            return .tabla(c, cortado: cortado)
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
