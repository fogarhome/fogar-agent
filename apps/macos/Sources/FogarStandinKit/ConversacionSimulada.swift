import FogarWire
import Foundation

// The stand-in agent's conversations (IPC v7): the same rules the core applies, as a pure state
// machine with no clock and no socket, so `swift test` can check it. `fogar-standin` drives it with
// timers (the scripted replies, partials and deadlines live there). Synthetic data only.

/// Limits mirrored from `fogar_ports::ipc` / `fogar_core::conversation` (SEND_TEXT_MAX_BYTES,
/// MAX_ENTRIES, CONVERSATION_MAX_TEXT_BYTES, LIST_MAX).
public enum LimitesConversacion {
    public static let textoMaxBytes = 8 * 1024
    public static let entradasMax = 40
    public static let textoVistaMaxBytes = 48 * 1024
    public static let listaMax = 50
    /// Entries per older page (the core asks the gateway for 50; smaller here to see paging).
    public static let paginaAntiguos = 20
    /// `VOCABULARY_TERM_MAX_BYTES`, `VOCABULARY_RULE_MAX_BYTES`, `VOCABULARY_LIST_MAX`, `VOCABULARY_LEARNED_MAX`.
    public static let palabraMaxBytes = 40
    public static let reglaMaxBytes = 60
    public static let vocabularioMax = 200
    public static let aprendidoMax = 20
}

/// The answer the core gives to a conversation request from a peer that is not the signed app.
public let soloAppFirmada = WireResponse.refused(WireRefused(reason: "needs the signed Fogar app"))

/// What the agent knows of the conversations, and the single consent point's rules.
public struct ConversacionSimulada: Sendable {
    public var activity = WireActivity.idle
    public var live = ""
    public var draft: String?
    /// The conversation on screen; `nil` = none (the next text starts one).
    public private(set) var abierta: String?
    /// When each turn started (ms since 1970): set by the driver, as there is no clock here.
    public var inicios: [String: Int] = [:]
    /// `ACTIVITY_STEPS_MAX`.
    static let pasosActividadMax = 32
    /// Newest first, like the core's list.
    public private(set) var lista: [WireSummary] = []
    /// Out of the list, last archived first.
    public private(set) var archivadas: [WireSummary] = []
    /// Every conversation's entries (the stand-in keeps them all; the core fetches on open).
    private var hilos: [String: [WireEntry]] = [:]
    /// The files sent, in base64, by message.
    var archivos: [String: [String]] = [:]
    /// How every file asked for goes wrong; `nil`, it comes. See `pedirArchivo`.
    public var falloArchivos: String?
    public var mic: WireMic
    public var transcriber: WireService
    /// Shown in the status only (nothing plays over `/events`).
    public var tts: WireService
    public var notice: WireNotice?
    /// The account lacks `conversations:write`.
    public var soloLectura = false
    /// Whether the link to the gateway is ready (text and takes need it).
    public var listo: Bool
    /// This machine has no microphone the agent can use.
    public var sinMicro = false
    /// The connection that owns the open take (it ends with `discard` if that connection goes).
    public private(set) var tomaDe: Int?
    /// The open take is a dictation for another app: none of its words reach the shared view.
    public private(set) var deSistema = false
    /// The agents a new conversation may use (`/conversations/agents`) and the default one.
    public var agentes = ["main", "cocina"]
    public var agentePorDefecto: String? = "main"
    /// The agent chosen with «Nueva» for the next conversation (only remembered here).
    public private(set) var agenteNueva: String?
    /// This Mac is the person's notification device (unknown while not ready).
    public var avisosAqui = false
    /// Older history per conversation than what is on screen, oldest first (what the bounds push
    /// out of the screen joins it). Pages are cut from it by history id: nothing is consumed.
    private var antiguos: [String: [WireEntry]] = [:]
    /// Steps' texts by "turn#step" (`step_io`). Bounded: emptied past 200, like the core's cap.
    private var textosPaso: [String: WireStepIo] = [:]
    /// The reply being listened to (v8) and the connection that asked for it.
    public private(set) var escucha: WireListenView?
    private var escuchaDe: Int?
    private var siguiente = 1
    /// The person's words and rules (v10), as the gateway lists them. Synthetic.
    public private(set) var palabras: [WireVocabularyEntry] = []
    public private(set) var reglas: [WireVocabularyEntry] = []
    /// What the gateway last learned (the view's `learned`); the stand-in clears it after 30 s.
    public private(set) var aprendido: WireLearned?
    /// Every vocabulary answer is this refusal (to see each state of the app); `nil` = answer for real.
    public var vocabularioRechaza: WireVocabularyFailure?
    private var siguienteFila = 1
    private var secuenciaAprendido = 0
    /// Timers, reminders and their alerts (v20).
    public var avisos = AvisosSimulados()
    /// OpenClaw's group catalogue (v15), in its order; `nil` = a gateway before groups.
    public var grupos: [String]? = []
    /// Renaming and deleting a group need an administrator (the gateway's `manage`).
    public var admin = true

    public init(mic: WireMic = .notDetermined, transcriber: WireService = .up, tts: WireService = .up, listo: Bool = true,
                ejemplos: Bool = false) {
        self.mic = mic
        self.transcriber = transcriber
        self.tts = tts
        self.listo = listo
        if ejemplos {
            // Started on the web and not titled by OpenClaw yet (`title: null`): the oldest.
            crear("conv-web", titulo: nil, privada: true, cuando: "2026-11-20T18:30:00.123456789+00:00")
            hilos["conv-web"] = Self.pasado("¿Qué tiempo hará mañana en Lugo? Lo digo por la ropa",
                                           "Nubes y claros, sin lluvia hasta la noche: puedes tenderla fuera.", "web", 1)
            crear("conv-compra", titulo: "Lista de la compra", privada: true, cuando: "2026-11-26T19:12:00Z")
            hilos["conv-compra"] = Self.pasado("Añade leche y huevos", "Añadidos: leche y huevos.", "compra", 26)
            // Two pages and a bit of older history, to scroll up through.
            antiguos["conv-compra"] = (1...25).flatMap { n in
                Self.pasado("Apunta el producto \(n)", "Apuntado el producto \(n).", "compra", n)
            }
            crear("conv-serie", titulo: "La serie de esta noche", privada: false, cuando: "2026-11-27T09:40:00Z")
            hilos["conv-serie"] = Self.pasado("Pon la serie en el salón", "Puesta en la tele del salón.", "serie", 1)
            // Groups (v15): one with a conversation, one empty; the rest go «Sin grupo».
            grupos = ["Casa", "Trabajo"]
            _ = moverAGrupo("conv-compra", "Casa")
        }
    }

    /// Exchange `n` of history (ids `<conv>-<n>q` / `<conv>-<n>a`): like the core, history never
    /// says which device sent a message (`mine: false`).
    static func pasado(_ texto: String, _ respuesta: String, _ conv: String, _ n: Int) -> [WireEntry] {
        [
            .message(WireMessage(id: "", text: texto, mine: false, from_name: nil, state: .past, error_code: nil,
                                 history_id: "\(conv)-\(n)q", attachments: [])),
            .turn(WireTurn(turn_id: "", source: .mine, by_name: nil, by_self: false, reply: respuesta, progress: nil,
                           tool: nil, outcome: .done, error_code: nil, history_id: "\(conv)-\(n)a", steps: [])),
        ]
    }

    /// The history id of an entry from history.
    static func historia(_ e: WireEntry) -> String? {
        switch e {
        case .message(let m): m.history_id
        case .turn(let t): t.history_id
        }
    }

    /// Where older pages of `conv` start: its oldest history entry on screen.
    func desde(_ conv: String) -> String? { (hilos[conv] ?? []).lazy.compactMap(Self.historia).first }

    /// Whether the open conversation's history came (v18).
    public var carga = WireListState.ready

    public var entries: [WireEntry] { abierta.flatMap { hilos[$0] } ?? [] }

    public var vista: WireConversation {
        WireConversation(id: abierta, activity: activity, live: deSistema ? "" : live, draft: draft, entries: carga == .ready ? entries : [], state: abierta == nil ? .ready : carga, mic: mic,
                         transcriber: transcriber, notice: notice, read_only: soloLectura,
                         agents: agentes, default_agent: agentePorDefecto, notify_device: listo ? avisosAqui : nil,
                         has_older: abierta.map { !(antiguos[$0] ?? []).isEmpty } ?? false,
                         older_from: abierta.flatMap(desde), listen: escucha, learned: aprendido)

    }

    public func turno(_ id: String) -> WireTurn? {
        for (_, h) in hilos {
            for case .turn(let t) in h where t.turn_id == id { return t }
        }
        return nil
    }

    /// The turn running in `conversacion`, if any.
    public func turnoAbierto(en conversacion: String) -> WireTurn? {
        for case .turn(let t) in hilos[conversacion] ?? [] where t.outcome == nil && !t.turn_id.isEmpty { return t }
        return nil
    }

    /// Every running turn (v24), the one that started last at the end; `since_ms` only for those in `inicios`.
    public var enMarcha: [WireRunningTurn] {
        guard listo else { return [] }
        return lista.reversed().compactMap { c in
            guard let t = turnoAbierto(en: c.id) else { return nil }
            let pasos = t.steps.suffix(Self.pasosActividadMax).map {
                WireStep(step: $0.step, name: $0.name, state: $0.state, ms: $0.ms, detail: $0.detail, at: 0, io: false)
            }
            return WireRunningTurn(conversation: c.id, turn_id: t.turn_id, since_ms: inicios[t.turn_id], progress: t.progress,
                                   tool: t.tool, steps: pasos, steps_left_out: UInt32(t.steps.count - pasos.count))
        }
    }

    /// Where turn `id` runs.
    public func conversacion(de id: String) -> String? {
        hilos.first { _, h in h.contains { if case .turn(let t) = $0 { t.turn_id == id } else { false } } }?.key
    }

    // MARK: Requests (the core's answers)

    /// `send_text`: validated like `fogar-core::ipc::check_text`, then the engine's checks. With
    /// nothing open it creates a conversation (it opens). Returns where the text went, and whether
    /// it reached the agent at once (`delivered`) or waits behind a running turn (`pending`).
    /// `interrumpir` («Enviar ya», ignored when it creates): the running turn ends `interrupted`
    /// first and the queue goes on as it was, as in the gateway; `siguiente` is a pending text that
    /// was delivered by that (answered first; this one then waits behind it).
    public mutating func enviarTexto(_ texto: String, interrumpir: Bool = false)
        -> (respuesta: WireResponse, en: String?, entregado: Bool, siguiente: String?) {
        if texto.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return (.textRefused(WireTextRefused(reason: .empty)), nil, false, nil) }
        if texto.utf8.count > LimitesConversacion.textoMaxBytes { return (.textRefused(WireTextRefused(reason: .tooLong)), nil, false, nil) }
        if activity == .recording { return (.textRefused(WireTextRefused(reason: .recording)), nil, false, nil) }
        if soloLectura { return (.textRefused(WireTextRefused(reason: .missingScope)), nil, false, nil) }
        if !listo { return (.textRefused(WireTextRefused(reason: .notReady)), nil, false, nil) }
        notice = nil
        draft = nil
        let conv: String
        var siguienteTexto: String?
        if let a = abierta {
            conv = a
            if interrumpir, let t = turnoAbierto(en: conv) { siguienteTexto = cerrar(t.turn_id, .interrupted) }
        } else {
            conv = "conv-\(siguiente)"
            siguiente += 1
            crear(conv, titulo: String(texto.prefix(40)), privada: true, cuando: nil)
            abierta = conv
            agenteNueva = nil
        }
        let entregado = mensaje(texto, en: conv, mio: true, de: nil, esperar: siguienteTexto != nil)
        return (.textAccepted, conv, entregado, siguienteTexto)
    }

    /// `conversation_create` with no message: a chat to send files to.
    public mutating func crearVacio() -> String {
        let conv = "conv-\(siguiente)"
        siguiente += 1
        crear(conv, titulo: "Archivos", privada: true, cuando: nil)
        return conv
    }

    /// `message_send`, whole: the text of the message when it was taken, and whether it was delivered.
    public mutating func enviarArchivos(_ cuerpo: [String: Any], en conv: String) -> (RespuestaSimulada, texto: String?, entregado: Bool) {
        guard hilos[conv] != nil else { return (.error(404, "Conversation not found"), nil, false) }
        var vistos: [WireAttachment] = [], datos: [String] = []
        for (i, a) in (cuerpo["attachments"] as? [[String: Any]] ?? []).enumerated() {
            guard let b = a["data"] as? String, let d = Data(base64Encoded: b), !d.isEmpty else {
                return (RespuestaSimulada(422, ["detail": ["code": "invalid_attachment", "index": i]]), nil, false)
            }
            datos.append(b)
            vistos.append(WireAttachment(index: UInt32(i), name: a["name"] as? String ?? "", mime: a["mime"] as? String ?? "",
                                         size: UInt32(d.count), width: nil, height: nil))
        }
        let texto = cuerpo["text"] as? String ?? ""
        if cuerpo["interrupt"] as? Bool == true, let t = turnoAbierto(en: conv) { _ = cerrar(t.turn_id, .interrupted) }
        let id = "m\(siguiente)"
        archivos[id] = datos
        let entregado = mensaje(texto, en: conv, mio: true, de: nil, adjuntos: vistos)
        return (RespuestaSimulada(202, ["message_id": id]), texto, entregado)
    }

    /// A chat with files of every kind (`ArchivoSimulado`), as the history gives them.
    public mutating func ponerArchivos() {
        let conv = "conv-archivos"
        crear(conv, titulo: "Archivos de prueba", privada: true, cuando: "2026-11-27T11:00:00Z")
        hilos[conv] = ArchivoSimulado.todos().enumerated().map { n, m in
            let id = "archivos-\(n)q"
            archivos[id] = m.archivos.map { $0.datos.base64EncodedString() }
            let vistos = m.archivos.enumerated().map { i, a in
                WireAttachment(index: UInt32(i), name: a.nombre, mime: a.mime, size: UInt32(a.datos.count),
                               width: a.ancho.map(UInt32.init), height: a.alto.map(UInt32.init))
            }
            return .message(WireMessage(id: "", text: m.texto, mine: false, from_name: nil, state: .past, error_code: nil, history_id: id, attachments: vistos))
        }
    }

    /// A chat where Fogar leaves files (`CasoArchivos`), with older pages that have them too.
    public mutating func ponerRespuestas() {
        let conv = "conv-respuestas"
        crear(conv, titulo: "Archivos de Fogar", privada: true, cuando: "2026-11-27T12:00:00Z")
        func cambio(_ caso: CasoArchivos, _ n: Int) -> [WireEntry] {
            var e = Self.pasado(caso.pregunta, caso.respuesta.texto, "respuestas", n)
            if case .turn(let w) = e[1] {
                var t = Turno(w)
                (t.files, t.files_left_out) = dejar(caso, mensaje: w.history_id ?? "")
                e[1] = .turn(t.wire)
            }
            return e
        }
        let casos = CasoArchivos.allCases
        antiguos[conv] = (1...24).flatMap { n in
            n % 4 == 0 ? cambio([.imagen, .varios, .solo][n / 4 % 3], n) : Self.pasado("Apunta el gasto \(n)", "Apuntado el gasto \(n).", "respuestas", n)
        }
        hilos[conv] = casos.enumerated().flatMap { i, c in cambio(c, 25 + i) }
    }

    /// The files of `caso` in the live turn `id`, as its `turn_end` brings them.
    public mutating func entregar(_ id: String, _ caso: CasoArchivos) {
        let f = dejar(caso, mensaje: "\(id)a")
        cambiar(id) { ($0.files, $0.files_left_out) = f }
    }

    /// What was on its way in `id` comes, or it is known that it will not (`CasoArchivos.falla`). It
    /// did not say its message, so the agent reads the whole chat again: what had ended is history now.
    public mutating func llegan(_ id: String) {
        let mensaje = "\(id)a"
        let hay = archivos[mensaje]?.count ?? 0
        defer { releer(id) }
        cambiar(id) { t in
            t.files = t.files.enumerated().map { i, f in
                guard f.error == "attachment_pending" else { return f }
                let bien = i < hay
                return WireReplyFile(message_id: bien ? mensaje : nil, index: bien ? UInt32(i) : nil, name: f.name, mime: f.mime,
                                     size: f.size, width: f.width, height: f.height, error: bien ? nil : "attachment_not_delivered")
            }
        }
    }

    private mutating func releer(_ id: String) {
        guard let conv = conversacion(de: id) else { return }
        hilos[conv] = hilos[conv]?.map { e in
            switch e {
            case .turn(let t) where t.outcome == .done && !t.turn_id.isEmpty:
                .turn(WireTurn(turn_id: "", source: .mine, by_name: nil, by_self: false, reply: t.reply, progress: nil, tool: nil, outcome: .done,
                               error_code: nil, history_id: t.history_id ?? "\(t.turn_id)a", steps: [], files: t.files, files_left_out: t.files_left_out))
            case .message(let m) where m.state == .delivered:
                .message(WireMessage(id: "", text: m.text, mine: false, from_name: nil, state: .past, error_code: nil,
                                     history_id: m.history_id ?? m.id, attachments: m.attachments))
            default: e
            }
        }
    }

    /// Kept to be asked for, and as a reply names them.
    private mutating func dejar(_ caso: CasoArchivos, mensaje: String) -> ([WireReplyFile], UInt32) {
        let r = caso.respuesta
        // Up to the first that will never come: the rest keep their place.
        archivos[mensaje] = r.archivos.prefix { $0.error == nil || $0.error == "attachment_pending" && caso != .falla }.map { $0.datos.base64EncodedString() }
        return (r.archivos.enumerated().map { i, a in
            let camino = a.error == "attachment_pending" || a.error == "attachment_not_delivered"
            return WireReplyFile(message_id: camino ? nil : mensaje, index: camino ? nil : UInt32(i), name: a.nombre, mime: a.mime,
                                 size: UInt32(a.datos.count), width: a.ancho.map(UInt32.init), height: a.alto.map(UInt32.init), error: a.error)
        }, r.fuera)
    }

    /// `message_file`. `falloArchivos`: `offline|timeout|busy|grande` the agent's; `roto`, half of it
    /// comes; a status, or one with its `detail` (`410 attachment_deleted`), the gateway's (`lento` is
    /// the driver's: it has the clock).
    public func pedirArchivo(_ sub: String?) -> [WireResponse] {
        func no(_ f: WireGatewayFailure) -> [WireResponse] { [.gatewayFailed(WireGatewayFailed(reason: f))] }
        let bien = sub.flatMap(archivo)
        switch falloArchivos {
        case "offline": return no(.offline)
        case "timeout": return no(.timeout)
        case "busy": return no(.busy)
        case "grande": return no(.tooLarge)
        case "roto": return PasarelaSimulada.partes(RespuestaSimulada(crudo: String((bien ?? "").prefix(400))))
        case let f?:
            let p = f.split(separator: " ", maxSplits: 1)
            if let n = p.first.flatMap({ UInt16($0) }) {
                let suyo = [404: "attachment_not_found", 409: "attachment_pending", 413: "attachment_too_large", 422: "attachment_not_allowed",
                            429: "too_many_transfers", 502: "orchestrator_error", 503: "orchestrator_unavailable"][n]
                return PasarelaSimulada.partes(.error(n, p.count > 1 ? String(p[1]) : suyo ?? "simulated"))
            }
        case nil: break
        }
        return PasarelaSimulada.partes(bien.map(RespuestaSimulada.init(crudo:)) ?? .error(404, "attachment_not_found"))
    }

    /// A file sent, in base64: `sub` is `message/index`.
    public func archivo(_ sub: String) -> String? {
        let p = sub.split(separator: "/")
        guard p.count == 2, let i = Int(p[1]), let a = archivos[String(p[0])], a.indices.contains(i) else { return nil }
        return a[i]
    }

    /// A person's message in `conv` (another device's when `mio` is false). `true` = delivered (no
    /// turn runs there and `esperar` is off), else pending behind it.
    @discardableResult
    public mutating func mensaje(_ texto: String, en conv: String, mio: Bool, de nombre: String?, esperar: Bool = false,
                                 adjuntos: [WireAttachment] = []) -> Bool {
        let entregado = !esperar && turnoAbierto(en: conv) == nil
        let id = "m\(siguiente)"
        siguiente += 1
        anadir(.message(WireMessage(id: id, text: texto, mine: mio, from_name: mio ? nil : nombre,
                                    state: entregado ? .delivered : .pending, error_code: nil, history_id: nil, attachments: adjuntos)), en: conv)
        return entregado
    }

    /// `capture_start` from connection `conexion` (subscribed or not): the single consent point.
    /// Dictation is off until PR 5: no gateway transcriber is ever `up`, so a ready Mac is refused
    /// `no_transcriber` (`--transcriber up` lets the take's look be developed).
    public mutating func empezarToma(conexion: Int, suscrita: Bool, sistema: Bool = false) -> WireResponse {
        let motivo: WireCaptureRefusal? =
            if !suscrita { .notSubscribed }
            else if tomaDe != nil || activity == .recording || activity == .transcribing { .busy }
            else if mic == .notDetermined { .permissionNotDetermined }
            else if mic == .denied || mic == .restricted { .permissionDenied }
            else if sinMicro { .noMicrophone }
            else if !listo { .notReady }
            else if transcriber != .up { .noTranscriber }
            else { nil }
        if let motivo { return .captureRefused(WireCaptureRefused(reason: motivo)) }
        tomaDe = conexion
        deSistema = sistema
        avisos.callar()
        escucha = nil // starting to dictate stops a reply's voice
        escuchaDe = nil
        activity = .recording
        live = ""
        notice = nil
        return .captureStarted
    }

    /// A `transcription_partial` while recording.
    public mutating func parcial(_ texto: String) {
        guard activity == .recording else { return }
        live = texto
    }

    /// `capture_end` from connection `conexion`: only the take's owner ends it; idempotent.
    /// Returns the transcript to send when `then` is `send`, or to hand over (it may be empty)
    /// when it is `deliver`: the activity is `transcribing` until `entregada`.
    public mutating func terminarToma(_ then: WireThen, conexion: Int) -> (respuesta: WireResponse, enviar: String?) {
        guard tomaDe == conexion else { return (.captureEnded, nil) }
        return terminarToma(then)
    }

    /// Ends the open take whoever owns it (the agent's own cuts and a lost connection).
    mutating func terminarToma(_ then: WireThen) -> (respuesta: WireResponse, enviar: String?) {
        guard activity == .recording else { return (.captureEnded, nil) }
        let texto = live.trimmingCharacters(in: .whitespacesAndNewlines)
        tomaDe = nil
        live = ""
        activity = .idle
        switch then {
        case .discard:
            return (.captureEnded, nil)
        case .deliver:
            activity = .transcribing
            return (.captureEnded, texto)
        case .review:
            draft = texto.isEmpty ? nil : texto
            return (.captureEnded, nil)
        case .send:
            return (.captureEnded, texto.isEmpty ? nil : texto)
        }
    }

    /// The dictation's text went to its owner.
    public mutating func entregada() {
        if activity == .transcribing { activity = .idle }
    }

    /// The agent cut the take on its own (silence or safety limit): to review, never sent.
    public mutating func cortarToma(_ motivo: WireNotice) {
        guard activity == .recording else { return }
        _ = terminarToma(.review)
        notice = motivo
    }

    /// The connection that owned the take closed or stopped being subscribed: discard. Its
    /// listen stops too.
    public mutating func conexionPerdida(_ conexion: Int) {
        if tomaDe == conexion { _ = terminarToma(.discard) }
        if escuchaDe == conexion { escucha = nil; escuchaDe = nil }
        if avisos.vozDe == conexion { avisos.callar() }
    }

    // MARK: Listen (v8)

    /// `listen`: the reply named in the open conversation starts loading (the one before stops).
    /// One that is not a finished reply with text is `unavailable`. No sound: only the states.
    public mutating func escuchar(_ l: WireListen, conexion: Int) -> WireResponse {
        guard listo, l.conversation == abierta else { return .actionRefused(WireActionRefused(reason: .notReady)) }
        if soloLectura { return .actionRefused(WireActionRefused(reason: .missingScope)) }
        let hay = entries.contains {
            guard case .turn(let t) = $0, t.outcome != nil, !t.reply.isEmpty else { return false }
            return l.history_id.map { $0 == t.history_id } ?? (l.turn_id == t.turn_id && !t.turn_id.isEmpty)
        }
        avisos.callar() // one voice at a time
        escucha = WireListenView(conversation: l.conversation, turn_id: l.turn_id, history_id: l.history_id, state: hay ? .loading : .unavailable)
        escuchaDe = conexion
        return .listenStarted
    }

    /// The voice is ready: it plays.
    public mutating func sonar() {
        if let e = escucha, e.state == .loading { escucha = WireListenView(conversation: e.conversation, turn_id: e.turn_id, history_id: e.history_id, state: .playing) }
    }

    /// Playback ended: nothing is listened to.
    public mutating func acabarEscucha() {
        if escucha?.state == .playing { escucha = nil; escuchaDe = nil }
    }

    /// `stop_listening`: idempotent.
    public mutating func pararEscucha() -> WireResponse {
        avisos.callar()
        escucha = nil
        escuchaDe = nil
        return .listenStopped
    }

    // MARK: Alerts (v20)

    /// `alert_shown`: its voice starts, once, unless the person dictates or something sounds.
    public mutating func avisoVisto(_ id: String, conexion: Int, ahora: Date) -> WireResponse {
        let ocupado = activity == .recording || activity == .transcribing || escucha?.state == .loading
            || escucha?.state == .playing || avisos.vozDe != nil
        avisos.enPantalla(id, callado: ocupado, conexion: conexion, ahora: ahora)
        return .alertDone
    }

    /// `listen_alert`: the person asked, so it replaces whatever sounds.
    public mutating func escucharAviso(_ id: String, conexion: Int) -> WireResponse {
        guard listo, avisos.hay(id) else { return .actionRefused(WireActionRefused(reason: .notReady)) }
        escucha = nil
        escuchaDe = nil
        avisos.callar()
        avisos.hablar(id, conexion: conexion)
        return .listenStarted
    }

    /// `alert_seen`, `snooze_alert`, `cancel_automation`, `continue_order`: writes on the gateway.
    public mutating func zanjarAviso(_ r: WireRequest, ahora: Date) -> WireResponse {
        guard listo else { return .actionRefused(WireActionRefused(reason: .notReady)) }
        if soloLectura { return .actionRefused(WireActionRefused(reason: .missingScope)) }
        switch r {
        case .alertSeen(let a): avisos.visto(a.id)
        case .snoozeAlert(let a):
            guard avisos.posponer(a.id, ahora: ahora) else { return .actionRefused(WireActionRefused(reason: .limitReached)) }
        case .cancelAutomation(let a): avisos.cancelar(a.id)
        case .continueOrder(let a):
            guard avisos.continuar(a.id) else { return .actionRefused(WireActionRefused(reason: .notWaiting)) }
        default: return .refused(WireRefused(reason: "unsupported request"))
        }
        return .alertDone
    }

    /// `cancel_turn`: the open conversation's turn ends `cancelled`, and its pending messages are
    /// withdrawn (they disappear, as in the gateway).
    public mutating func cancelar() -> WireResponse {
        guard let conv = abierta else { return .turnCancelSent }
        guard listo else { return .turnCancelNotReady }
        // Withdrawn first: ending the turn would deliver the next pending message.
        hilos[conv]?.removeAll { if case .message(let m) = $0 { m.state == .pending } else { false } }
        if let t = turnoAbierto(en: conv) { cerrar(t.turn_id, .cancelled) }
        return .turnCancelSent
    }

    /// `open_conversation`.
    public mutating func abrir(_ id: String) -> WireResponse {
        guard lista.contains(where: { $0.id == id }) else { return .refused(WireRefused(reason: "unknown conversation")) }
        abierta = id // a listen plays on: it belongs to its conversation
        return .conversationOpened
    }

    /// `new_conversation`: nothing open; `agente` must be one of `agentes` (no call otherwise).
    public mutating func nueva(agente: String? = nil) -> WireResponse {
        if let agente, !agentes.contains(agente) { return .actionRefused(WireActionRefused(reason: .agentNotAllowed)) }
        agenteNueva = agente
        abierta = nil
        return .conversationOpened
    }

    /// `withdraw`: a pending message of the open conversation goes (any device's). One that already
    /// started, or is not there, is answered `withdrawn` all the same and nothing changes.
    public mutating func quitar(_ id: String) -> WireResponse {
        guard listo, let conv = abierta else { return .actionRefused(WireActionRefused(reason: .notReady)) }
        if soloLectura { return .actionRefused(WireActionRefused(reason: .missingScope)) }
        hilos[conv]?.removeAll { if case .message(let m) = $0 { m.id == id && m.state == .pending } else { false } }
        return .withdrawn
    }

    /// `load_older`: the page of history before `antes` (a page's `next`; `nil`: the view's
    /// `older_from`), oldest first. Stateless, like the core.
    public func masAntiguos(antes: String? = nil) -> WireResponse {
        guard listo, let conv = abierta else { return .actionRefused(WireActionRefused(reason: .notReady)) }
        let todo = (antiguos[conv] ?? []) + (hilos[conv] ?? []).filter { Self.historia($0) != nil }
        guard let antes = antes ?? desde(conv), let i = todo.firstIndex(where: { Self.historia($0) == antes }) else {
            return .actionRefused(WireActionRefused(reason: .noHistoryId))
        }
        let pagina = Array(todo[..<i].suffix(LimitesConversacion.paginaAntiguos))
        let mas = i > pagina.count
        return .olderPage(WireOlderPage(conversation: conv, entries: pagina, has_more: mas,
                                        next: mas ? pagina.first.flatMap(Self.historia) : nil))
    }

    /// `set_notify_device`.
    public mutating func avisos(_ on: Bool) -> WireResponse {
        guard listo else { return .actionRefused(WireActionRefused(reason: .notReady)) }
        avisosAqui = on
        return .notifyDeviceSet
    }

    /// `request_mic_permission`: the system prompt, answered `concede` or not.
    public mutating func pedirPermiso(concede: Bool) -> WireResponse {
        if mic == .notDetermined { mic = concede ? .granted : .denied }
        return .micPermission(WireMicPermission(state: mic))
    }

    // MARK: Vocabulary (v10)

    /// Like the core: a text within the gateway's limits (trimmed, 1...`max` bytes).
    static func cabe(_ s: String, _ max: Int) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty || t.utf8.count > max ? nil : t
    }

    private func rechazo(_ f: WireVocabularyFailure) -> WireResponse {
        .vocabularyRefused(WireVocabularyRefused(reason: f))
    }

    /// Why no vocabulary request can be answered now (`nil`: it can).
    private func vocabularioNoDisponible(escribe: Bool) -> WireResponse? {
        if let f = vocabularioRechaza { return rechazo(f) }
        if !listo { return rechazo(.notReady) }
        if escribe && soloLectura { return rechazo(.missingScope) }
        return nil
    }

    /// `list_vocabulary`.
    public func listarVocabulario(_ kind: WireVocabularyKind) -> WireResponse {
        if let r = vocabularioNoDisponible(escribe: false) { return r }
        return .vocabularyList(WireVocabularyList(kind: kind, entries: kind == .term ? palabras : reglas))
    }

    /// `add_vocabulary_term`: the row that is already there is answered as it is.
    public mutating func anadirPalabra(_ term: String) -> WireResponse {
        if let r = vocabularioNoDisponible(escribe: true) { return r }
        guard let t = Self.cabe(term, LimitesConversacion.palabraMaxBytes) else { return rechazo(.invalid) }
        if let ya = palabras.first(where: { $0.term == t }) { return .vocabularyAdded(ya) }
        guard palabras.count < LimitesConversacion.vocabularioMax else { return rechazo(.full) }
        let e = WireVocabularyEntry(kind: .term, id: nuevaFila(), term: t, from: nil, to: nil, learned: false)
        palabras.append(e)
        return .vocabularyAdded(e)
    }

    /// `add_vocabulary_rule`: the same `from` with another `to` is a conflict.
    public mutating func anadirRegla(from: String, to: String) -> WireResponse {
        if let r = vocabularioNoDisponible(escribe: true) { return r }
        guard let de = Self.cabe(from, LimitesConversacion.reglaMaxBytes),
              let a = Self.cabe(to, LimitesConversacion.reglaMaxBytes) else { return rechazo(.invalid) }
        if let ya = reglas.first(where: { $0.from == de }) { return ya.to == a ? .vocabularyAdded(ya) : rechazo(.conflict) }
        guard reglas.count < LimitesConversacion.vocabularioMax else { return rechazo(.full) }
        let e = WireVocabularyEntry(kind: .rule, id: nuevaFila(), term: nil, from: de, to: a, learned: false)
        reglas.append(e)
        return .vocabularyAdded(e)
    }

    /// `delete_vocabulary`: a row that is already gone is answered `vocabulary_deleted` all the same.
    /// Like the core, the notice forgets the row too (an empty notice goes), so a later `aprende`
    /// that joins it cannot bring it back.
    public mutating func borrarVocabulario(_ kind: WireVocabularyKind, id: Int) -> WireResponse {
        if let r = vocabularioNoDisponible(escribe: true) { return r }
        if kind == .term { palabras.removeAll { $0.id == id } } else { reglas.removeAll { $0.id == id } }
        if let a = aprendido {
            let quedan = a.entries.filter { !($0.kind == kind && $0.id == id) }
            aprendido = quedan.isEmpty ? nil : WireLearned(seq: a.seq, entries: quedan)
        }
        return .vocabularyDeleted
    }

    private mutating func nuevaFila() -> Int {
        defer { siguienteFila += 1 }
        return siguienteFila
    }

    /// The gateway learned a word (`regla == nil`) or a rule (`texto` heard, `regla` written): it
    /// joins the list and the view's notice, which a second event extends (the core's merge, at
    /// most `LimitesConversacion.aprendidoMax` entries).
    /// What the gateway already has is not learned again (no event): `false` then.
    @discardableResult
    public mutating func aprender(_ texto: String, regla: String? = nil) -> Bool {
        if regla == nil, palabras.contains(where: { $0.term == texto }) { return false }
        if regla != nil, reglas.contains(where: { $0.from == texto }) { return false }
        let e = regla.map { WireVocabularyEntry(kind: .rule, id: nuevaFila(), term: nil, from: texto, to: $0, learned: true) }
            ?? WireVocabularyEntry(kind: .term, id: nuevaFila(), term: texto, from: nil, to: nil, learned: true)
        if e.kind == .term { palabras.append(e) } else { reglas.append(e) }
        secuenciaAprendido += 1
        let todas = (aprendido?.entries ?? []) + [e]
        aprendido = WireLearned(seq: secuenciaAprendido, entries: Array(todas.suffix(LimitesConversacion.aprendidoMax)))
        return true
    }

    /// The notice goes (shown long enough).
    public mutating func olvidarAprendido() { aprendido = nil }

    // MARK: The gateway's side (scripted by the stand-in)

    /// `turn_start` in `conv`: a person's turn (`por`: the device that started it, `nil` = this
    /// Mac) or a push. The conversation is marked «en marcha» and goes to the top.
    public mutating func abrirTurno(source: WireSource, en conv: String, por nombre: String? = nil) -> String {
        let id = "t\(siguiente)"
        siguiente += 1
        anadir(.turn(WireTurn(turn_id: id, source: source, by_name: source == .push ? nil : nombre,
                              by_self: source == .mine && nombre == nil, reply: "", progress: .preparing,
                              tool: nil, outcome: nil, error_code: nil, history_id: nil, steps: [])), en: conv)
        marcar(conv, enMarcha: true)
        return id
    }

    public mutating func progreso(_ id: String, _ p: WireProgress, herramienta: String? = nil) {
        cambiar(id) { $0.progress = p; $0.tool = p == .tool ? herramienta : nil }
    }

    /// A step (`turn_step`): placed at the reply's length the first time, updated in place after;
    /// its texts are kept for `step_io`, like the core's store.
    public mutating func paso(_ id: String, _ n: UInt32, _ estado: WireStepState, nombre: String? = nil, ms: UInt32? = nil,
                              detalle: String? = nil, entrada: String? = nil, salida: String? = nil) {
        guard let t = turno(id) else { return }
        let previo = t.steps.firstIndex { $0.step == n }
        let viejo = previo.map { t.steps[$0] }
        let at = viejo?.at ?? UInt32(t.reply.utf16.count)
        if textosPaso.count >= 200 { textosPaso.removeAll() }
        let io = textosPaso["\(id)#\(n)"]
        let textos = (detalle ?? io?.detail, entrada ?? io?.input, salida ?? io?.output)
        textosPaso["\(id)#\(n)"] = WireStepIo(turn: id, step: n, found: true, detail: textos.0, input: textos.1,
                                               output: textos.2, cut: false)
        let p = WireStep(step: n, name: nombre ?? viejo?.name, state: estado, ms: ms ?? viejo?.ms,
                         detail: textos.0, at: at, io: textos.1 != nil || textos.2 != nil)
        cambiar(id) { if let previo { $0.steps[previo] = p } else { $0.steps.append(p) } }
    }

    /// `step_io`: what the core answers from its store.
    public func entradaSalida(_ turno: String, _ n: UInt32) -> WireResponse {
        .stepIo(textosPaso["\(turno)#\(n)"] ?? WireStepIo(turn: turno, step: n, found: false, detail: nil, input: nil,
                                                          output: nil, cut: false))
    }

    /// Reply tokens: progress clears once text flows.
    public mutating func texto(_ id: String, _ trozo: String) {
        cambiar(id) { $0.reply += trozo; $0.progress = nil; $0.tool = nil }
    }

    /// `turn_end`. The first message waiting in that conversation is delivered: its text is
    /// returned (the stand-in answers it next).
    @discardableResult
    public mutating func cerrar(_ id: String, _ outcome: WireOutcome, codigo: String? = nil) -> String? {
        guard turno(id)?.outcome == nil, let conv = conversacion(de: id) else { return nil }
        cambiar(id) {
            $0.outcome = outcome
            $0.progress = nil
            $0.tool = nil
            $0.error_code = outcome == .error ? codigo : nil
        }
        marcar(conv, enMarcha: false)
        guard let i = hilos[conv]?.firstIndex(where: { if case .message(let m) = $0 { m.state == .pending } else { false } }),
              case .message(let m)? = hilos[conv]?[i]
        else { return nil }
        hilos[conv]?[i] = .message(WireMessage(id: m.id, text: m.text, mine: m.mine, from_name: m.from_name,
                                               state: .delivered, error_code: nil, history_id: nil, attachments: m.attachments))
        return m.text
    }

    // MARK: Groups (v15): the gateway's answers, without OpenClaw.

    private func nombreValido(_ n: String) -> String? {
        let t = n.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty || t.utf8.count > 128 ? nil : t
    }

    private static func no(_ f: WireGroupFailure) -> WireResponse { .groupRefused(WireGroupRefused(reason: f)) }

    private mutating func agrupar(_ cambio: (String?) -> String?) {
        lista = lista.map {
            WireSummary(id: $0.id, title: $0.title, private: $0.private, last_turn_at: $0.last_turn_at,
                        running: $0.running, group: cambio($0.group), agent: $0.agent, device: $0.device, deleting: $0.deleting)
        }
    }

    /// `create_group`: an existing one is no error; 100 at most.
    public mutating func crearGrupo(_ nombre: String) -> WireResponse {
        guard listo, grupos != nil else { return Self.no(.notReady) }
        guard let n = nombreValido(nombre) else { return Self.no(.invalid) }
        if grupos?.contains(n) == false {
            guard (grupos?.count ?? 0) < 100 else { return Self.no(.tooMany) }
            grupos?.append(n)
        }
        return .groupDone
    }

    /// `false`: there is no such conversation.
    public mutating func archivar(_ id: String, _ si: Bool) -> Bool {
        if si, let i = lista.firstIndex(where: { $0.id == id }) {
            archivadas.insert(lista.remove(at: i), at: 0)
        } else if !si, let i = archivadas.firstIndex(where: { $0.id == id }) {
            lista.insert(archivadas.remove(at: i), at: 0)
        }
        return (lista + archivadas).contains { $0.id == id }
    }

    /// `false`: there is no such conversation.
    public mutating func eliminar(_ id: String) -> Bool {
        guard (lista + archivadas).contains(where: { $0.id == id }) else { return false }
        lista.removeAll { $0.id == id }
        archivadas.removeAll { $0.id == id }
        hilos[id] = nil
        if abierta == id { abierta = nil }
        return true
    }

    /// `move_to_group`: before its first message a conversation has no OpenClaw session (502).
    public mutating func moverAGrupo(_ id: String, _ grupo: String?) -> WireResponse {
        guard listo, grupos != nil else { return Self.no(.notReady) }
        guard let c = lista.first(where: { $0.id == id }) else { return Self.no(.notFound) }
        guard c.last_turn_at != nil else { return Self.no(.unavailable) }
        var g: String?
        if let grupo {
            guard let n = nombreValido(grupo) else { return Self.no(.invalid) }
            if grupos?.contains(n) == false { grupos?.append(n) }
            g = n
        }
        lista = lista.map { $0.id == id ? WireSummary(id: $0.id, title: $0.title, private: $0.private,
                                                       last_turn_at: $0.last_turn_at, running: $0.running, group: g,
                                                       agent: $0.agent, device: $0.device, deleting: $0.deleting) : $0 }
        return .groupDone
    }

    public mutating func renombrarGrupo(_ nombre: String, a nuevo: String) -> WireResponse {
        guard listo, grupos != nil else { return Self.no(.notReady) }
        guard admin else { return Self.no(.forbidden) }
        guard let n = nombreValido(nuevo) else { return Self.no(.invalid) }
        guard let i = grupos?.firstIndex(of: nombre) else { return Self.no(.notFound) }
        if n != nombre, grupos?.contains(n) == true { return Self.no(.exists) }
        grupos?[i] = n
        agrupar { $0 == nombre ? n : $0 }
        return .groupDone
    }

    public mutating func borrarGrupo(_ nombre: String) -> WireResponse {
        guard listo, grupos != nil else { return Self.no(.notReady) }
        guard admin else { return Self.no(.forbidden) }
        guard let i = grupos?.firstIndex(of: nombre) else { return Self.no(.notFound) }
        grupos?.remove(at: i)
        agrupar { $0 == nombre ? nil : $0 }
        return .groupDone
    }

    // MARK: Helpers

    private mutating func crear(_ id: String, titulo: String?, privada: Bool, cuando: String?) {
        lista.insert(WireSummary(id: id, title: titulo, private: privada, last_turn_at: cuando, running: false, group: nil,
                                 agent: "main", device: "MacBook Air de Sito", deleting: false), at: 0)
        if lista.count > LimitesConversacion.listaMax { lista.removeLast() }
        hilos[id] = hilos[id] ?? []
    }

    private mutating func marcar(_ conv: String, enMarcha: Bool) {
        guard let i = lista.firstIndex(where: { $0.id == conv }) else { return }
        let c = lista.remove(at: i)
        let nueva = WireSummary(id: c.id, title: c.title, private: c.private,
                                last_turn_at: enMarcha ? c.last_turn_at : "2026-11-27T12:00:00Z", running: enMarcha,
                                group: c.group, agent: c.agent, device: c.device, deleting: c.deleting)
        lista.insert(nueva, at: enMarcha ? 0 : i)
    }

    private mutating func anadir(_ e: WireEntry, en conv: String) {
        var h = hilos[conv] ?? []
        h.append(e)
        // Bounded like the core's store: at most 40 entries and 48 KB of text, oldest first.
        while h.count > LimitesConversacion.entradasMax { quitarPrimera(&h, de: conv) }
        while h.count > 1, h.reduce(0, { $0 + Self.bytes($1) }) > LimitesConversacion.textoVistaMaxBytes {
            quitarPrimera(&h, de: conv)
        }
        hilos[conv] = h
    }

    /// The bounds push the oldest entry off the screen; history that goes is older history now.
    private mutating func quitarPrimera(_ h: inout [WireEntry], de conv: String) {
        let e = h.removeFirst()
        if Self.historia(e) != nil { antiguos[conv, default: []].append(e) }
    }

    static func bytes(_ e: WireEntry) -> Int {
        switch e {
        case .message(let m): m.text.utf8.count
        case .turn(let t): t.reply.utf8.count
        }
    }

    private mutating func cambiar(_ id: String, _ f: (inout Turno) -> Void) {
        guard let conv = conversacion(de: id), var h = hilos[conv],
              let i = h.firstIndex(where: { if case .turn(let t) = $0 { t.turn_id == id } else { false } }),
              case .turn(let w) = h[i]
        else { return }
        var t = Turno(w)
        f(&t)
        h[i] = .turn(t.wire)
        hilos[conv] = h
        // The text bound holds as replies grow, too.
        while h.count > 1, h.reduce(0, { $0 + Self.bytes($1) }) > LimitesConversacion.textoVistaMaxBytes {
            quitarPrimera(&h, de: conv)
            hilos[conv] = h
        }
    }
}

/// A mutable copy of a `WireTurn` (the generated struct has `let` fields).
struct Turno {
    var w: WireTurn
    var reply: String
    var progress: WireProgress?
    var tool: String?
    var outcome: WireOutcome?
    var error_code: String?
    var steps: [WireStep]
    var files: [WireReplyFile]
    var files_left_out: UInt32

    init(_ t: WireTurn) {
        w = t; reply = t.reply; progress = t.progress; tool = t.tool; outcome = t.outcome; error_code = t.error_code
        steps = t.steps; files = t.files; files_left_out = t.files_left_out
    }

    var wire: WireTurn {
        WireTurn(turn_id: w.turn_id, source: w.source, by_name: w.by_name, by_self: w.by_self, reply: reply,
                 progress: progress, tool: tool, outcome: outcome, error_code: error_code, history_id: w.history_id, steps: steps,
                 files: files, files_left_out: files_left_out)
    }
}
