import FogarWire
import Foundation

/// Why a call to the gateway did not end as asked.
nonisolated enum FalloPasarela: Error, Equatable {
    /// No agent, or not provably ours.
    case sinAgente
    /// The agent has no gateway now, or lost it half way.
    case sinConexion
    /// No answer in time.
    case sinRespuesta
    case ocupado
    /// It carried a password or a key and Tailscale does not vouch for the address: nothing was sent.
    case sinProteger
    /// The gateway said no: its HTTP status and its `detail` code (`last_owner`, `missing_scope`…).
    case rechazado(Int, codigo: String?)
    case ilegible
    /// The gateway answered more than the agent can bring: what it said is lost.
    case demasiado
    /// The agent did not take it as it was, too large for instance: nothing was sent.
    case noVale

    /// A write may have gone through: the relay says `offline` for any cut, also after sending.
    /// Read again and say what is known; never repeat it alone.
    var incierta: Bool { self == .sinRespuesta || self == .sinConexion || self == .ilegible || self == .demasiado }

    /// The same, also when a proxy on the way lost the gateway's answer (it has no code of ours).
    var quizaHecho: Bool {
        switch self {
        case .rechazado(502, nil), .rechazado(504, nil): true
        default: incierta
        }
    }

    /// For the person when the screen has nothing more precise for that code.
    var texto: String {
        switch self {
        case .sinAgente: "Fogar no está en marcha en este Mac."
        case .sinConexion: "No hay conexión con Fogar."
        case .sinRespuesta: "Fogar no ha contestado a tiempo."
        case .ocupado: "Fogar está ocupado. Prueba dentro de un momento."
        case .sinProteger: "No se ha enviado: Tailscale no reconoce el equipo de Fogar. Comprueba que está encendido en este Mac."
        case .rechazado(401, _), .rechazado(403, _): "Tu cuenta no tiene permiso para esto."
        case .rechazado(404, _): "Ya no existe."
        case .rechazado(429, _): "Demasiados intentos. Espera un poco."
        case .rechazado(500..., _): "Fogar ha tenido un problema."
        case .rechazado: "Fogar no ha aceptado el cambio."
        case .noVale: "No se puede enviar así."
        case .ilegible: "Fogar ha contestado algo que esta app no entiende."
        case .demasiado: "Fogar ha contestado más de lo que esta app puede recibir."
        }
    }
}

/// The gateway's settings and house, through the agent's closed list of operations
/// (`gateway_call`): the app never names a route and never holds the credential. Each call has its
/// own short connection, so a slow one never holds the conversation's. Nothing is kept or logged:
/// passwords go up and device keys and pairing codes come down here.
nonisolated struct Pasarela: Sendable {
    let socketPath: String
    let verificacion: VerificacionPar
    private let turno = Turno(libres: 2) // what the agent serves, House's stream apart
    /// Files on their own, one each way: slow ones never hold what the screens ask for.
    private let subida = Turno(libres: 1)
    private let bajada = Turno(libres: 1)

    init(socketPath: String, verificacion: VerificacionPar) {
        self.socketPath = socketPath
        self.verificacion = verificacion
    }

    /// Between one look and the next at something under way: 2 s, and more and more while it fails.
    static func espera(fallos: Int) -> Duration { .seconds(min(2 << min(fallos, 5), 60)) }

    /// `cuerpo`: `NSNull()` for a JSON null. Returns the body of a 2xx.
    @discardableResult
    func pedir(_ op: WireGatewayOp, id: String? = nil, sub: String? = nil, cuerpo: [String: Any]? = nil) async throws(FalloPasarela) -> Data {
        let (estado, datos) = try await responder(op, id: id, sub: sub, cuerpo: cuerpo)
        guard (200..<300).contains(estado) else { throw .rechazado(estado, codigo: Self.codigo(datos)) }
        return datos
    }

    /// The gateway's answer whatever its status, for a screen that also reads a refusal's body.
    func responder(_ op: WireGatewayOp, id: String? = nil, sub: String? = nil, cuerpo: [String: Any]? = nil) async throws(FalloPasarela) -> (estado: Int, datos: Data) {
        // The agent's own longest deadline for these is 60 s, and it always answers.
        try await responder(Self.llamada(op, id, sub, cuerpo), en: turno, plazo: .seconds(70))
    }

    /// `message_send`: the message to chat `id`, its files inside. The answer whatever its status.
    /// `sigue`: still for the same account, once its turn comes.
    func enviar(_ cuerpo: Data, a id: String, sigue: @escaping @MainActor () -> Bool) async throws(FalloPasarela) -> (estado: Int, datos: Data) {
        try await responder(Self.llamada(.messageSend, id, nil, nil), trozos: cuerpo, en: subida, plazo: .seconds(160), sigue: sigue)
    }

    /// The bytes of a file of a message.
    func archivo(_ indice: UInt32, de mensaje: String, en id: String, sigue: @escaping @MainActor () -> Bool) async throws(FalloPasarela) -> Data {
        let (estado, datos) = try await responder(Self.llamada(.messageFile, id, "\(mensaje)/\(indice)", nil), en: bajada, plazo: .seconds(160), sigue: sigue)
        guard (200..<300).contains(estado) else { throw .rechazado(estado, codigo: Self.codigo(datos)) }
        guard let d = Data(base64Encoded: datos) else { throw .ilegible }
        return d
    }

    private func responder(_ llamada: WireRequest, trozos: Data? = nil, en turno: Turno, plazo: Duration,
                           sigue: @escaping @MainActor () -> Bool = { true }) async throws(FalloPasarela) -> (estado: Int, datos: Data) {
        await turno.entrar()
        guard await sigue() else {
            await turno.salir()
            throw .sinConexion
        }
        let r: Result<(Int, Data), FalloPasarela>
        do {
            r = .success(try await withDeadline(plazo) { [self] in
                let c = try await abrir(llamada)
                defer { c.cancel() }
                if let trozos { try await Self.mandar(trozos, por: c) }
                var todo = Data()
                while true {
                    let p = try await Self.parte(c)
                    todo.append(Data(p.text.utf8))
                    if p.last { return (Int(p.status), todo) }
                }
            })
        } catch { r = .failure(Self.fallo(error)) }
        await turno.salir()
        return try r.get()
    }

    func leer<T: Decodable>(_ tipo: T.Type, _ op: WireGatewayOp, id: String? = nil, sub: String? = nil, cuerpo: [String: Any]? = nil) async throws(FalloPasarela) -> T {
        let datos = try await pedir(op, id: id, sub: sub, cuerpo: cuerpo)
        do { return try JSONDecoder().decode(tipo, from: datos) } catch { throw .ilegible }
    }

    /// `house_stream`: the gateway's bytes as text, until it closes (about 25 s: ask again) or the
    /// task that reads is cancelled, which closes the connection and so the agent's stream.
    func flujo(_ op: WireGatewayOp) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { salida in
            let t = Task {
                do {
                    let c = try await withDeadline(.seconds(15)) { [self] in try await abrir(Self.llamada(op, nil, nil, nil)) }
                    defer { c.cancel() }
                    while true {
                        let p = try await Self.parte(c)
                        guard (200..<300).contains(p.status) else {
                            throw FalloPasarela.rechazado(Int(p.status), codigo: Self.codigo(Data(p.text.utf8)))
                        }
                        if !p.text.isEmpty { salida.yield(p.text) }
                        if p.last { break }
                    }
                    salida.finish()
                } catch { salida.finish(throwing: Self.fallo(error)) }
            }
            salida.onTermination = { _ in t.cancel() }
        }
    }

    private static func llamada(_ op: WireGatewayOp, _ id: String?, _ sub: String?, _ cuerpo: [String: Any]?) throws(FalloPasarela) -> WireRequest {
        var texto: String?
        if let cuerpo {
            guard let d = try? JSONSerialization.data(withJSONObject: cuerpo) else { throw .ilegible }
            texto = String(decoding: d, as: UTF8.self)
        }
        return .gatewayCall(WireGatewayCall(op: op, id: id, sub: sub, body: texto))
    }

    /// Each part when the agent asks for it: with another behind, it could not tell who wrote it
    /// and would close. Its limit for one is 24 KiB, never half a character.
    private static func mandar(_ cuerpo: Data, por c: FramedConnection) async throws {
        var i = cuerpo.startIndex
        repeat {
            guard try await respuesta(c) == nil else { throw FalloPasarela.ilegible }
            var j = min(i + 24 * 1024, cuerpo.endIndex)
            while j < cuerpo.endIndex, cuerpo[j] & 0xC0 == 0x80 { j -= 1 }
            let p = WireGatewayBody(text: String(decoding: cuerpo[i..<j], as: UTF8.self), last: j == cuerpo.endIndex)
            try await c.send(WireCodec.encode(WireRequest.gatewayBody(p)))
            i = j
        } while i < cuerpo.endIndex
    }

    private func abrir(_ llamada: WireRequest) async throws -> FramedConnection {
        let c = try await FramedConnection.connect(path: socketPath, verificacion: verificacion)
        do {
            try await AgentLink.handshake(c, verificacion)
            try await c.send(WireCodec.encode(llamada))
            return c
        } catch {
            c.cancel()
            throw error
        }
    }

    private static func parte(_ c: FramedConnection) async throws -> WireGatewayPart {
        while true { if let p = try await respuesta(c) { return p } }
    }

    /// A part of the answer; nil, the next one of the body may go.
    private static func respuesta(_ c: FramedConnection) async throws -> WireGatewayPart? {
        while true {
            switch try WireCodec.decodeResponse(await c.receive()) {
            case .gatewayPart(let p): return p
            case .gatewayNext: return nil
            case .gatewayFailed(let f):
                throw switch f.reason {
                case .offline: FalloPasarela.sinConexion
                case .insecure: FalloPasarela.sinProteger
                case .timeout: FalloPasarela.sinRespuesta
                case .busy: FalloPasarela.ocupado
                case .tooLarge: FalloPasarela.demasiado
                case .invalid: FalloPasarela.noVale
                }
            case .refused: throw FalloPasarela.sinAgente
            default: continue
            }
        }
    }

    private static func fallo(_ e: Error) -> FalloPasarela {
        switch e {
        case let f as FalloPasarela: f
        case LinkError.unavailable, LinkError.notOurAgent, is CommandError: .sinAgente
        case is DecodingError: .ilegible
        default: .sinRespuesta
        }
    }

    /// The gateway's `detail`: a code, or an object with one. A validation list has none.
    static func codigo(_ datos: Data) -> String? {
        let detalle = (try? JSONSerialization.jsonObject(with: datos) as? [String: Any])?["detail"]
        return detalle as? String ?? (detalle as? [String: Any])?["code"] as? String
    }
}

/// At most `libres` calls at once; the rest wait their turn.
private actor Turno {
    private var libres: Int
    private var cola: [CheckedContinuation<Void, Never>] = []
    init(libres: Int) { self.libres = libres }

    func entrar() async {
        if libres > 0 { libres -= 1 } else { await withCheckedContinuation { cola.append($0) } }
    }

    func salir() {
        if cola.isEmpty { libres += 1 } else { cola.removeFirst().resume() }
    }
}
