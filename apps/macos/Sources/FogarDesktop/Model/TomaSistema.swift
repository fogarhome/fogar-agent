import FogarWire
import Foundation

/// One dictation from any app (spec S10), on a connection of its own: opened when the shortcut is
/// pressed and gone with the take, so nothing is open at rest and a slow request of the chat never
/// holds its text up. The agent answers with exactly one `dictated`; closing the connection throws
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
        case texto(String, parcial: Bool)
        /// Why there is no take, or no text. The last event, like `texto`.
        case fallo(String)
    }

    private let modo: WireCaptureMode
    private let gesto: WireGesture
    private let socketPath: String
    private let verificacion: VerificacionPar
    private let alPasar: (Suceso) -> Void
    private var tarea: Task<Void, Never>?
    private var conexion: FramedConnection?
    private var plazo: Task<Void, Never>?
    private var abierta = false
    private var fin = false
    private var acabada = false
    private var tirada = false
    /// The agent's worst case after an end: connect 10 s, write 5, wait 15, close 1.
    private static let plazoTexto = Duration.seconds(35)

    init(_ modo: ModoDictado, silencio: UInt16, socketPath: String = AgentLink.defaultSocketPath,
         verificacion: VerificacionPar = AgentLink.verificacionPorDefecto, alPasar: @escaping (Suceso) -> Void) {
        self.modo = switch modo {
        case .mantener: .hold
        case .manosLibres: .handsFree
        case .hastaCallar: .auto(WireAutoMode(silence_ms: silencio))
        }
        gesto = modo == .mantener ? .hold : .toggle
        self.socketPath = socketPath
        self.verificacion = verificacion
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
            conexion?.cancel()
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
        plazo = Task { [conexion] in
            try? await Task.sleep(for: d)
            if !Task.isCancelled { conexion?.cancel() }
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
            let v = verificacion
            let c = try await FramedConnection.connect(path: socketPath, verificacion: v)
            defer { c.cancel() }
            guard !acabada else { return }
            conexion = c
            esperar(.seconds(10))
            try await ConversationLink.saludar(c, v)
            // The agent takes a dictation only from a connection that is subscribed.
            try await c.send(WireCodec.encode(WireRequest.subscribeConversation))
            try await c.send(WireCodec.encode(WireRequest.captureStart(WireCaptureStart(gesture: gesto, mode: modo, then: .deliver))))
            while !acabada || tirada {
                try await recibir(WireCodec.decodeResponseTolerante(await c.receive()), c)
            }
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

    private func recibir(_ r: WireResponse, _ c: FramedConnection) async throws {
        switch r {
        case .captureStarted:
            abierta = true
            avisar(.abierta)
            // The agent ends every take at 5 minutes and always answers.
            if fin { enviarFin() } else { esperar(.seconds(330)) }
        case .captureLevel(let n) where !fin:
            avisar(.nivel(n.level))
        case .conversation(let v) where abierta && !fin && v.activity == .transcribing:
            // The agent ended it (a silence, a cut).
            fin = true
            esperar(Self.plazoTexto)
            avisar(.transcribiendo)
        case .dictated(let d):
            acabar(.texto(d.text, parcial: d.partial))
        case .captureRefused(let m) where m.reason == .permissionNotDetermined:
            // The system asks now; the next press dictates.
            acabar(.fallo(Textos.dictadoPideMicro))
            esperar(.seconds(120))
            defer { plazo?.cancel() }
            try await c.send(WireCodec.encode(WireRequest.requestMicPermission))
            while true {
                if case .micPermission = try WireCodec.decodeResponseTolerante(await c.receive()) { return }
            }
        case .captureRefused(let m):
            acabar(.fallo(Textos.rechazoToma(m.reason)))
        case .refused(let m):
            acabar(.fallo(Textos.rechazo(m.reason)))
        default:
            break
        }
    }
}
