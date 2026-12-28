import FogarWire
import Foundation

/// One dictation from any app (spec S10), on a connection of its own, gone with the take, so a slow
/// request of the chat never holds its text up. The connection may come ready from `ReservaToma`;
/// the microphone is only ever opened by the shortcut. The agent answers with exactly one `dictated`; closing the connection throws
/// the take away in the agent. The text is never logged nor kept here.
final class TomaSistema {
    enum Suceso: Equatable {
        /// It goes on (after `espera`): the microphone is being opened.
        case abriendo
        /// The microphone is open: from here on every word counts.
        case abierta
        /// The voice's level, 0–255.
        case nivel(UInt8)
        /// The microphone is closed (the person, a silence or a cut): the words are on their way.
        case transcribiendo
        /// `incompleto`: words were lost or cut, and why.
        case texto(String, parcial: Bool, incompleto: WireIncompleteReason? = nil)
        /// Why there is no take, or no text. The last event, like `texto`.
        case fallo(String)
    }

    private let modo: WireCaptureMode
    private let gesto: WireGesture
    private let reserva: ReservaToma
    private let alPasar: (Suceso) -> Void
    private var tarea: Task<Void, Never>?
    private var linea: LineaToma?
    private var conexion: FramedConnection?
    private var plazo: Task<Void, Never>?
    private var abierta = false
    private var fin = false
    private var acabada = false
    private var tirada = false
    private var pidiendoMicro = false
    /// The conversation's activity as the frames since the take began tell it; `nil` until one
    /// says it (a whole view, or a patch with `head`: IPC v23 sends it only when it changed).
    private var actividad: WireActivity?
    /// The agent's worst case after an end: connect 10 s, write 5, wait 15, close 1.
    private static let plazoTexto = Duration.seconds(35)

    init(_ modo: ModoDictado, silencio: UInt16, reserva: ReservaToma, alPasar: @escaping (Suceso) -> Void) {
        self.modo = switch modo {
        case .mantener: .hold
        case .manosLibres: .handsFree
        case .hastaCallar: .auto(WireAutoMode(silence_ms: silencio))
        }
        gesto = modo == .mantener ? .hold : .toggle
        self.reserva = reserva
        self.alPasar = alPasar
    }

    /// `espera`: how long a key that others also use (Fn + arrow) must be held to be a dictation.
    func empezar(espera: Duration = .zero) {
        guard tarea == nil else { return }
        tarea = Task { await correr(espera) }
    }

    /// The person ended it: its text comes. Before the microphone is open, as soon as it is.
    func terminar() {
        guard !fin else { return }
        fin = true
        if abierta { enviarFin() }
    }

    /// Throws it away: nothing more is heard from it. After its last event it does nothing: the
    /// take closes by itself, maybe after the system's question for the microphone.
    func cancelar() {
        guard !acabada else { return }
        acabada = true
        plazo?.cancel()
        guard abierta, fin, let c = conexion else {
            tarea?.cancel()
            linea?.cerrar()
            return
        }
        // Already being transcribed: closing alone would leave the agent busy until its words came.
        tirada = true
        esperar(.seconds(1))
        Task { try? await c.send(WireCodec.encode(WireRequest.captureEnd(WireCaptureEnd(then: .discard)))) }
    }

    private func acabar(_ s: Suceso) {
        guard !acabada else { return }
        acabada = true
        plazo?.cancel()
        alPasar(s)
    }

    private func avisar(_ s: Suceso) {
        if !acabada { alPasar(s) }
    }

    private func enviarFin() {
        guard let c = conexion else { return }
        esperar(Self.plazoTexto)
        Task {
            do { try await c.send(WireCodec.encode(WireRequest.captureEnd(WireCaptureEnd(then: .deliver)))) } catch { c.cancel() }
        }
    }

    /// How long the agent has for what comes next; past it the connection goes, and the take with it.
    private func esperar(_ d: Duration) {
        plazo?.cancel()
        plazo = Task { [linea] in
            try? await Task.sleep(for: d)
            if !Task.isCancelled { linea?.cerrar() }
        }
    }

    private func correr(_ espera: Duration) async {
        do {
            if espera > .zero {
                try await Task.sleep(for: espera)
                // Released before it was a dictation: a tap of the key.
                guard !fin else { return acabar(.texto("", parcial: false)) }
            }
            avisar(.abriendo)
            let l = reserva.coger()
            linea = l
            // The next one only once this one is gone: the agent has few places.
            defer { l.cerrar(); reserva.devolver() }
            esperar(.seconds(10))
            let (c, tramas) = try await l.usar()
            guard !acabada else { return }
            conexion = c
            try await c.send(WireCodec.encode(WireRequest.captureStart(WireCaptureStart(gesture: gesto, mode: modo, then: .deliver))))
            for try await trama in tramas {
                try await recibir(WireCodec.decodeResponseTolerante(trama), c)
                if acabada, !tirada, !pidiendoMicro { return }
            }
            throw LinkError.closed
        } catch LinkError.unavailable {
            acabar(.fallo(Textos.fallo(CommandError.agentNotRunning)))
        } catch LinkError.notOurAgent {
            acabar(.fallo(Textos.fallo(CommandError.notOurAgent)))
        } catch let e as CommandError {
            acabar(.fallo(Textos.fallo(e)))
        } catch {
            acabar(.fallo(abierta ? Textos.dictadoPerdido : Textos.fallo(CommandError.noAnswer)))
        }
    }

    /// The agent ended it (a silence, a cut).
    private func transcribiendoSiToca() {
        guard abierta, !fin, actividad == .transcribing else { return }
        fin = true
        esperar(Self.plazoTexto)
        avisar(.transcribiendo)
    }

    private func recibir(_ r: WireResponse, _ c: FramedConnection) async throws {
        switch r {
        case .captureStarted:
            abierta = true
            avisar(.abierta)
            // The agent ends every take at 5 minutes and always answers.
            if fin { enviarFin() } else { esperar(.seconds(330)) }
        case .captureLevel(let n) where !fin:
            avisar(.nivel(n.level))
        case .conversation(let v):
            actividad = v.activity
            transcribiendoSiToca()
        case .conversationPatch(let p):
            // Only the activity matters here, and it travels in `head`: no need to rebuild the
            // entries (the frames before the take were thrown away unread, so there is no base).
            if let h = p.head { actividad = h.activity }
            transcribiendoSiToca()
        case .dictated(let d):
            acabar(.texto(d.text, parcial: d.partial, incompleto: d.incomplete))
        case .captureRefused(let m) where m.reason == .permissionNotDetermined:
            // The system asks now; the next press dictates.
            acabar(.fallo(Textos.dictadoPideMicro))
            pidiendoMicro = true
            esperar(.seconds(120))
            try await c.send(WireCodec.encode(WireRequest.requestMicPermission))
        case .micPermission where pidiendoMicro:
            pidiendoMicro = false
            plazo?.cancel()
        case .captureRefused(let m):
            acabar(.fallo(Textos.rechazoToma(m.reason)))
        case .refused(let m):
            acabar(.fallo(Textos.rechazo(m.reason)))
        default:
            break
        }
    }
}

/// A connection for one take: both signatures checked and subscribed, which is what the agent asks
/// before it takes a dictation. What arrives before the take is thrown away unread.
final class LineaToma {
    private(set) var cerrada = false
    private let apertura: Task<FramedConnection, any Error>
    private var lectura: Task<Void, Never>?
    private var tramas: AsyncThrowingStream<Data, any Error>.Continuation?

    init(socketPath: String, verificacion v: VerificacionPar) {
        let apertura = Task {
            // Checking a signature for the first time in a while has taken over 2 s.
            let c = try await FramedConnection.connect(path: socketPath, verificacion: v, timeout: .seconds(10))
            return try await withDeadline(.seconds(10)) {
                try await ConversationLink.saludar(c, v)
                try await c.send(WireCodec.encode(WireRequest.subscribeConversation))
                // Its answer first: the agent closes on a request with another one already behind it.
                switch try WireCodec.decodeResponse(await c.receive()) {
                case .conversationSubscribed: return c
                case .refused: throw CommandError.refused
                default: throw CommandError.unexpected
                }
            }
        }
        self.apertura = apertura
        lectura = Task { [weak self] in
            do {
                let c = try await apertura.value
                while true {
                    let t = try await c.receive()
                    self?.tramas?.yield(t)
                }
            } catch {
                self?.cerrada = true
                self?.tramas?.finish(throwing: error)
            }
        }
    }

    /// From here on, what the agent says. Once.
    func usar() async throws -> (FramedConnection, AsyncThrowingStream<Data, any Error>) {
        let c = try await apertura.value
        guard !cerrada else { throw LinkError.closed }
        let (s, k) = AsyncThrowingStream.makeStream(of: Data.self, throwing: (any Error).self)
        tramas = k
        return (c, s)
    }

    func cerrar() {
        cerrada = true
        apertura.cancel()
        lectura?.cancel() // Its read closes the socket.
    }
}

/// Keeps one `LineaToma` ready while dictation is on. After a while idle, the two signature checks
/// took 1 to 2.5 s, and every word said meanwhile was lost.
final class ReservaToma {
    private let socketPath: String
    private let verificacion: VerificacionPar
    private var activa = false
    private(set) var lista: LineaToma?
    private var enUso = 0

    init(socketPath: String = AgentLink.defaultSocketPath, verificacion: VerificacionPar = AgentLink.verificacionPorDefecto) {
        self.socketPath = socketPath
        self.verificacion = verificacion
    }

    /// At launch, and whenever the app becomes active: the agent may have started again.
    func activar() {
        activa = true
        reponer()
    }

    func desactivar() {
        activa = false
        lista?.cerrar()
        lista = nil
    }

    /// A take's is gone.
    func devolver() {
        enUso -= 1
        reponer()
    }

    private func reponer() {
        guard activa, enUso == 0, lista?.cerrada != false else { return }
        lista = LineaToma(socketPath: socketPath, verificacion: verificacion)
    }

    /// The ready one, or a new one.
    func coger() -> LineaToma {
        enUso += 1
        defer { lista = nil }
        if let lista, !lista.cerrada { return lista }
        return LineaToma(socketPath: socketPath, verificacion: verificacion)
    }
}
