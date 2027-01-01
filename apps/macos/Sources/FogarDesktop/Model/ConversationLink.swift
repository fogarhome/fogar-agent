import FogarWire
import Foundation
import Observation

/// The conversation connection's state. The view itself is `ConversationLink.vista`.
enum EnlaceConversacion: Equatable {
    /// First attempt, or between attempts after the agent went away.
    case buscando
    /// No agent on the socket.
    case sinAgente
    /// The agent answered `refused`: the conversation is only for the app signed like the agent.
    case soloAppFirmada
    /// The agent speaks another version, sends something this app cannot read, or is not provably
    /// our agent (`AgentLink` says which).
    case noDisponible
    /// Subscribed: the agent pushes the latest view on every change.
    case viva
}

/// Every field of a view but its entries and its live text (`ConversationLink.cabecera`), with the
/// wire's names: what the helpers (`grabando`, `sonando`, `agentes`, `estadoMicro`, the learned
/// notice...) and the list read. A streamed token changes none of these.
struct CabeceraConversacion: Equatable {
    var id: String?
    var activity: WireActivity
    var state: WireListState
    var mic: WireMic
    var transcriber: WireService
    var notice: WireNotice?
    var read_only: Bool
    var agents: [String]
    var default_agent: String?
    var notify_device: Bool?
    var has_older: Bool
    var older_from: String?
    var listen: WireListenView?
    var learned: WireLearned?

    init(_ v: WireConversation) {
        id = v.id
        activity = v.activity
        state = v.state
        mic = v.mic
        transcriber = v.transcriber
        notice = v.notice
        read_only = v.read_only
        agents = v.agents
        default_agent = v.default_agent
        notify_device = v.notify_device
        has_older = v.has_older
        older_from = v.older_from
        listen = v.listen
        learned = v.learned
    }
}

/// What the helpers ask of a view's entries (`ConversationLink.resumen`), never their text: it
/// changes when a turn starts or ends or a message comes or goes, not with a streamed token.
struct ResumenEntradas: Equatable {
    /// No entries (also with no view at all).
    var vacia = true
    /// A turn runs (it has a run id and no outcome) or a message waits: what `cancelable` reads
    /// besides the activity.
    var turnoEnMarcha = false
    /// Some entry is history (`Conversacion.esHistoria`).
    var conHistoria = false
    /// The text of the first message (`Conversacion.primerMensaje` over the entries).
    var primerMensaje: String?
    /// The messages waiting, in order (`Conversacion.pendientes`).
    var pendientes: [WireMessage] = []
    /// The reply of the last entry once its turn is done (VoiceOver reads it out); `nil` while it grows.
    var ultimaHecha: String?
    /// The files of the last reply, said, also when it is history: apart, so that its text is not read
    /// again when one comes.
    var ultimosArchivos: String?
    /// Some of them are on their way.
    var archivosEnCamino = false
    /// Which reply that is, history or not: its text and the names of its files.
    var cual: Cual?
    struct Cual: Equatable { let texto: String, nombres: Set<String> }

    init() {}

    init(_ entradas: [WireEntry]) {
        vacia = entradas.isEmpty
        for e in entradas {
            switch e {
            case .turn(let t):
                if t.outcome == nil && !t.turn_id.isEmpty { turnoEnMarcha = true }
            case .message(let m):
                if primerMensaje == nil { primerMensaje = m.enUnaLinea }
                if m.state == .pending {
                    turnoEnMarcha = true
                    pendientes.append(m)
                }
            }
            if !conHistoria && Conversacion.esHistoria(e) { conHistoria = true }
        }
        if case .turn(let t)? = entradas.last, t.outcome == .done {
            if !t.turn_id.isEmpty { ultimaHecha = t.reply }
            ultimosArchivos = Textos.archivosDeRespuesta(t)
            cual = Cual(texto: t.reply.trimmingCharacters(in: .whitespacesAndNewlines), nombres: Set(t.files.map(\.name)))
            archivosEnCamino = t.files.contains { $0.error == "attachment_pending" }
        }
    }
}

/// What VoiceOver hears of the last reply: its text once, when it is complete, with its files; one
/// that comes later, alone.
struct VozRespuesta {
    struct Dicha: Equatable {
        var chat, texto, archivos: String?
        var enCamino = false
        var cual: ResumenEntradas.Cual?

        init(chat: String?, _ r: ResumenEntradas = .init()) {
            (self.chat, texto, archivos, enCamino, cual) = (chat, r.ultimaHecha, r.ultimosArchivos, r.archivosEnCamino, r.cual)
        }
    }
    /// What was said with files on their way. The agent may read the whole chat again for them, and the
    /// reply comes back as history, which is not news but for this.
    private var espera: Dicha?

    mutating func oir(_ r: Dicha, antes: Dicha) -> String? {
        if r.chat != espera?.chat { espera = nil }
        // Another reply may be the last by now. They share no id: history may have only the last message of
        // a live turn, so the end of its text and some of its files. In doubt, nothing is said.
        if let era = espera?.cual, let es = r.cual, !era.texto.hasSuffix(es.texto) || !es.nombres.isSubset(of: era.nombres) { espera = nil }
        let viva = r.texto != nil
        guard viva || espera != nil else { return nil }
        let texto = r.texto == antes.texto ? nil : r.texto.map(RespuestaMarkdown.plano)
        let archivos = r.archivos == (viva ? antes : espera)?.archivos ? nil : r.archivos
        if r.enCamino { espera = r } else if viva || r.archivos != nil { espera = nil }
        let dicho = [texto, archivos].compactMap { $0 }.filter { !$0.isEmpty }
        return dicho.isEmpty ? nil : "Fogar: \(dicho.joined(separator: ". "))"
    }
}

/// The app's conversation with the agent (IPC v7): ONE long connection that is subscribed to the
/// open conversation and to the list, and also carries the conversation's requests. It has to be
/// one: the agent only lets the subscribed connection start a take, and a take ends with
/// `discard` when its connection goes. (`request_mic_permission` is the exception: it may wait
/// for the person at the system prompt, so it goes on a single-use connection of its own and
/// never holds up a Cancel. So do v7's `withdraw`, `load_older` and `set_notify_device`, which
/// wait on a gateway call in the agent.)
///
/// No request ids on the wire: the agent answers a connection's requests in order, and the only
/// frames it sends unasked here are `conversation` and `conversation_patch`, `conversations`,
/// `conversation_groups` and what each watch pushes (approvals, the running turns, alerts, the
/// home's state); and `conversation_subscribed`, the answer to the re-subscription that asks for a
/// whole view again (`pedirEntera`). So every other frame answers the oldest request still waiting.
/// A request that gets no answer in time (counted from when its frame was written) closes the
/// connection (the order could no longer be trusted) and every waiting request fails; the loop
/// reconnects.
///
/// Before a byte is sent, the server is authenticated (`VerificacionPar`, ADR-0002 mirrored).
/// The app keeps the view in memory only: never on disk, never in logs.
@Observable
final class ConversationLink {
    private(set) var enlace: EnlaceConversacion = .buscando
    /// The latest view the agent pushed. Kept after the connection drops (shown as stale) and
    /// replaced by the next subscription's first push.
    private(set) var vista: WireConversation?
    /// Small parts of `vista`, each written only when its value changes (`proyectar`). `vista` is
    /// replaced on every token, and observation tracks the whole property, so a view that reads
    /// `vista?.activity` runs again on every token; one that reads `cabecera?.activity` does not.
    /// `cabecera`: `nil` exactly when `vista` is. `resumen`: empty with no view. `enDirecto`: the
    /// live transcript, "" with no view.
    private(set) var cabecera: CabeceraConversacion?
    private(set) var resumen = ResumenEntradas()
    private(set) var enDirecto = ""
    /// The conversations, newest first, as the agent last pushed them (kept like `vista`).
    private(set) var lista: [WireSummary] = []
    /// Whether `lista` is what the gateway has: one that did not come is not an empty one.
    private(set) var estadoLista = WireListState.loading
    /// The group catalogue in OpenClaw's order (IPC v15), kept like `lista`; `nil` = this gateway
    /// has no groups (or the agent does not know yet): the list shows none.
    private(set) var grupos: [String]?
    /// The home's state (IPC v9, administrators, while `vigilarCasa(true)` holds on this
    /// connection): the last read that parsed, and what went wrong with the latest one. An
    /// unparsable body counts as `unavailable`; `forbidden` (the agent stopped the watch) drops it.
    private(set) var casa: EstadoSistema?
    private(set) var casaError: WireSystemStateError?
    /// The approvals tray (IPC v10) as the agent last pushed it on this connection; `nil` while
    /// not subscribed (no connection, or refused): never a stale count.
    private(set) var permisos: WireApprovals?
    /// The alerts nobody has seen and the active timers and reminders (IPC v20), kept like `lista`
    /// (what the person does while offline fails next to its row). `nil` = this gateway has none:
    /// the app hides the feature.
    private(set) var alertas: [WireAlert]?
    private(set) var automatizaciones: [WireAutomation]?
    /// The turns running in every conversation (IPC v24), whole each time, while `mirarActividad`.
    /// Kept after a stop or a lost connection (shown as the last known until the next push);
    /// `nil` = not known.
    private(set) var enMarcha: [WireRunningTurn]?
    /// Actividad is in sight: asked again on each new connection.
    @ObservationIgnored private var mirando = false
    /// The latest watch turn taken (`nuevoTurnoCasa`).
    @ObservationIgnored private var turnoCasa = 0
    /// A watch is on (asked, not stopped): a read already on its way when the stop goes is dropped.
    @ObservationIgnored private var vigilando = false
    /// Called on every new view, before `vista` changes (the model takes the draft from here).
    @ObservationIgnored var alCambiar: (WireConversation) -> Void = { _ in }
    /// Called after `alertas` or «Recibir avisos en este Mac» changed, and when the connection drops (their voice ended with it).
    @ObservationIgnored var alCambiarAlertas: () -> Void = {}
    /// Called when the connection drops (any take on it ended with `discard` in the agent).
    @ObservationIgnored var alPerder: () -> Void = {}

    /// Called with each approvals push: the agent keeps a closed one for seconds only.
    @ObservationIgnored var alCambiarPermisos: ([WireApproval]) -> Void = { _ in }

    @ObservationIgnored let socketPath: String
    @ObservationIgnored let verificacion: VerificacionPar
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var nap: Task<Void, Never>?
    @ObservationIgnored private var conexion: FramedConnection?
    /// Requests sent on `conexion` and not answered yet, oldest first.
    @ObservationIgnored private var pendientes: [(id: UInt64, k: CheckedContinuation<WireResponse, any Error>)] = []
    /// Each waiting request's deadline, cancelled when its answer arrives.
    @ObservationIgnored private var plazos: [UInt64: Task<Void, Never>] = [:]
    @ObservationIgnored private var siguienteId: UInt64 = 0
    /// Sends go out one after another, in the order they were asked for (the answers' order).
    @ObservationIgnored private var cola: Task<Void, Never>?
    /// The side-request lane (`pedirAparte`): one runs, the rest wait in order. Bounded by the
    /// model (one page, one notice switch, one withdraw per pending message on screen).
    @ObservationIgnored private var aparteOcupado = false
    /// This connection's first requests are answered: from here a change of `mirando` is asked for
    /// at once; before, they end by asking for what is looked at then, so it is asked only once.
    @ObservationIgnored private var vigilaActividad = false
    /// Bumped when the account changes: what the one before left waiting in the lane is not sent.
    @ObservationIgnored private var cuenta = 0
    /// Forgotten on a live connection that has not pushed a view since: if it ends first, what is
    /// on show goes then.
    @ObservationIgnored private var olvidoPendiente = false
    /// The same for what comes in its own pushes: another view's must not count as theirs.
    @ObservationIgnored private var olvidoAlertas = false
    @ObservationIgnored private var olvidoAutomatizaciones = false
    @ObservationIgnored private var aparteEsperan: [CheckedContinuation<Void, Never>] = []
    /// The view as this connection's frames build it (IPC v23: whole views and patches); reset
    /// when the connection ends, since the next one starts with a whole view.
    @ObservationIgnored private var incremental = ConversacionIncremental()
    /// The `subscribe_conversation` sent to get the whole view again after a patch did not apply
    /// (`pedirEntera`), until a whole view comes; `nil` while none is on its way.
    @ObservationIgnored private var pidiendoEntera: UInt64?
    /// Closes the connection if that whole view does not come in time.
    @ObservationIgnored private var plazoEntera: Task<Void, Never>?
    /// That `subscribe_conversation` is written and its `conversation_subscribed` has not come
    /// yet; `cola` holds the next send until it does (`esperaCola`).
    @ObservationIgnored private var esperandoSuscrita: UInt64?
    @ObservationIgnored private var esperaCola: CheckedContinuation<Void, Never>?

    init(socketPath: String = AgentLink.defaultSocketPath, verificacion: VerificacionPar = AgentLink.verificacionPorDefecto) {
        self.socketPath = socketPath
        self.verificacion = verificacion
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { await run() }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        conexion?.cancel()
    }

    /// Cuts the backoff short (the agent came back, the person pressed «Reintentar»).
    func retryNow() {
        nap?.cancel()
    }

    /// Signed out, or another account: what the last connection left on show goes. Only without a
    /// connection: on a live one the agent pushes the emptied view and list itself, and it may have
    /// pushed the next person's already (it pushes on change only: emptied here, they would not
    /// come back).
    func olvidarCuenta() {
        cuenta += 1
        // Asked again: what the agent already pushed for whoever is next must not be lost here.
        enMarcha = nil
        if mirando, vigilaActividad { Task { await pedirActividad(true) } }
        olvidoPendiente = enlace == .viva
        olvidoAlertas = olvidoPendiente
        olvidoAutomatizaciones = olvidoPendiente
        if !olvidoPendiente { vaciar() }
    }

    private func vaciar() {
        olvidoPendiente = false
        vista = nil
        proyectar(nil)
        incremental = ConversacionIncremental()
        lista = []
        estadoLista = .loading
        grupos = nil
        casa = nil
        casaError = nil
        vaciarAlertas()
        alCambiarAlertas()
    }

    private func vaciarAlertas() {
        olvidoAlertas = false
        olvidoAutomatizaciones = false
        alertas = nil
        automatizaciones = nil
    }

    // MARK: Subscription

    private func run() async {
        var backoff = Duration.milliseconds(500)
        while !Task.isCancelled {
            var permanente = false
            var estuvoViva = false
            do {
                let v = verificacion
                let c = try await FramedConnection.connect(path: socketPath, verificacion: v)
                defer { c.cancel() }
                let (primera, rota) = try await withDeadline(.seconds(5)) { () -> (ConversacionIncremental, Bool) in
                    try await Self.saludar(c, v)
                    try await c.send(WireCodec.encode(WireRequest.subscribeConversation))
                    // `conversation_subscribed`, then the first view.
                    switch try WireCodec.decodeResponse(await c.receive()) {
                    case .conversationSubscribed: break
                    case .refused: throw CommandError.refused // not the signed app (strictly same signer)
                    default: throw CommandError.unexpected
                    }
                    // The list on the same connection: `list_subscribed`, then the first list (read
                    // by the loop below). The latest view pushed meanwhile is kept, built from
                    // the whole one and the patches after it (v23); `rota`: a patch did not apply.
                    try await c.send(WireCodec.encode(WireRequest.listConversations))
                    var ultima = ConversacionIncremental()
                    var rota = false
                    while true {
                        let (respuesta, exacta) = try WireCodec.decodeResponseToleranteExacta(await c.receive())
                        switch respuesta {
                        case .listSubscribed: return (ultima, rota)
                        case .conversation(let vista):
                            ultima.entera(vista, exacta: exacta)
                            rota = false
                        case .conversationPatch(let parche):
                            if ultima.aplicar(parche, exacta: exacta) == nil { rota = true }
                        case .refused: throw CommandError.refused
                        default: throw CommandError.unexpected
                        }
                    }
                }
                incremental = primera
                pidiendoEntera = nil
                if let actual = primera.vista { mostrar(actual) }
                conexion = c
                enlace = .viva
                estuvoViva = true
                if rota { pedirEntera() }
                // The approvals on this same connection (the agent caps connections): asked
                // after the handshake, whose loop takes no other frame; `approvals_subscribed`
                // answers it like any request, and the pushes follow.
                // The alerts the same way; an agent that refuses them has none to show.
                Task {
                    _ = try? await pedir(.watchApprovals)
                    if case .refused? = try? await pedir(.watchAlerts) {
                        recibir(.alerts(WireAlerts(alerts: nil)))
                        recibir(.automations(WireAutomations(automations: nil)))
                    }
                    guard conexion === c else { return }
                    vigilaActividad = true
                    if mirando { await pedirActividad(true) }
                }
                backoff = .milliseconds(500)
                defer { soltar(c) }
                while !Task.isCancelled {
                    let (respuesta, exacta) = try WireCodec.decodeResponseToleranteExacta(await c.receive())
                    recibir(respuesta, exacta: exacta)
                }
            } catch CommandError.refused {
                enlace = .soloAppFirmada; permanente = true
            } catch CommandError.versionMismatch, CommandError.unexpected, is DecodingError, LinkError.frame, LinkError.notOurAgent {
                enlace = .noDisponible; permanente = true
            } catch {
                // Lost after it worked (agent restart, a request with no answer): look again soon.
                enlace = estuvoViva ? .buscando : .sinAgente
            }
            await dormir(permanente ? .seconds(60) : backoff)
            backoff = min(backoff * 2, .seconds(8))
        }
    }

    /// `exacta`: false when a conversation or patch was read with entries left out
    /// (`WireCodec.decodeResponseToleranteExacta`).
    func recibir(_ r: WireResponse, exacta: Bool = true) {
        switch r {
        case .conversation(let v):
            incremental.entera(v, exacta: exacta)
            pidiendoEntera = nil
            // Still due: the re-subscription's own answer, which `cola` waits for.
            if esperandoSuscrita == nil {
                plazoEntera?.cancel()
                plazoEntera = nil
            }
            mostrar(v)
        case .conversationPatch(let p):
            if let v = incremental.aplicar(p, exacta: exacta) {
                mostrar(v)
            } else {
                // Never a wrongly joined text: what is on show stays until the whole view comes.
                pedirEntera()
            }
        case .conversationSubscribed:
            // Answers `pedirEntera`'s re-subscription (nothing else on this connection asks for
            // it after the handshake): the whole view follows, and the sends behind it may go.
            incremental.suscrita()
            soltarCola()
        case .conversations(let l):
            lista = l.conversations
            estadoLista = l.state
        case .conversationGroups(let g):
            grupos = g.groups
        case .approvals(let a):
            permisos = a
            alCambiarPermisos(a.items)
        case .activity(let a):
            // One on its way when the watch stopped is dropped.
            if mirando, enMarcha != a.turns { enMarcha = a.turns }
        case .alerts(let a):
            alertas = a.alerts
            olvidoAlertas = false
            alCambiarAlertas()
        case .automations(let a):
            automatizaciones = a.automations
            olvidoAutomatizaciones = false
        case .systemState(let s):
            guard vigilando else { break }
            if let json = s.json, let leido = EstadoSistema.leer(json) {
                // Written only when it differs, like `proyectar`.
                if casa != leido { casa = leido }
                if casaError != nil { casaError = nil }
            } else {
                let e = s.error ?? .unavailable
                if casaError != e { casaError = e }
                if e == .forbidden, casa != nil { casa = nil }
            }
        case .event, .status, .subscribed, .listSubscribed:
            break // nothing asked for these on this connection
        case .captureLevel, .dictated:
            break // pushes of a take (v14), never the answer to a request; `TomaSistema` has its own connection
        default:
            // The answer to the oldest request waiting. An answer nobody waits for (one that came
            // after its request timed out cannot: that closes the connection) is ignored.
            guard !pendientes.isEmpty else { return }
            let p = pendientes.removeFirst()
            plazos.removeValue(forKey: p.id)?.cancel()
            p.k.resume(returning: r)
        }
    }

    /// A new view, whole or rebuilt from a patch.
    private func mostrar(_ v: WireConversation) {
        // Before `vista` moves on: the model compares the new view with the one it replaces.
        alCambiar(v)
        let antes = vista?.notify_device
        vista = v
        proyectar(v)
        olvidoPendiente = false
        // Whether the orders' alerts come forward on this Mac.
        if antes != v.notify_device { alCambiarAlertas() }
    }

    /// Keeps `cabecera`, `resumen` and `enDirecto` in step with `vista`, right after it is written.
    /// Each is compared first and written only when it differs: observation would otherwise
    /// invalidate its readers on every write, equal or not.
    private func proyectar(_ v: WireConversation?) {
        let c = v.map { CabeceraConversacion($0) }
        if c != cabecera { cabecera = c }
        let r = v.map { ResumenEntradas($0.entries) } ?? ResumenEntradas()
        if r != resumen { resumen = r }
        let d = v?.live ?? ""
        if d != enDirecto { enDirecto = d }
    }

    /// A patch did not apply: asks the agent for the whole view again. `subscribe_conversation`
    /// on the same connection answers `conversation_subscribed` (taken by `recibir`, never as the
    /// answer to a request) and then the whole view. Nothing waits for it as a request, but it goes
    /// through `cola` so it keeps its place among the sends, and the next send waits for its
    /// `conversation_subscribed`: the agent closes a signed connection when a request has more
    /// bytes queued behind it (`MacIpcConn::attributable`), which would otherwise happen right
    /// after the handshake (`watch_approvals`) or with a Send or Cancel at the same moment. One at
    /// a time: until a whole view comes, the patches still on their way fail without asking again.
    /// If none comes in time the connection goes, like a request with no answer, and the loop
    /// reconnects.
    private func pedirEntera() {
        guard pidiendoEntera == nil, let c = conexion,
              let cuerpo = try? WireCodec.encode(WireRequest.subscribeConversation)
        else { return }
        siguienteId += 1
        let id = siguienteId
        pidiendoEntera = id
        let anterior = cola
        cola = Task {
            await anterior?.value
            // A whole view came meanwhile, or the connection dropped: nothing to write.
            guard pidiendoEntera == id, conexion === c else { return }
            // Set before the write: its answer may be read before this task runs again.
            esperandoSuscrita = id
            do {
                try await c.send(cuerpo)
            } catch {
                // Only this connection's hold: a late failure must not release a newer one.
                if esperandoSuscrita == id { esperandoSuscrita = nil }
                c.cancel()
                return
            }
            // The connection ended during the write (`soltar` released the hold): leave a newer
            // connection's deadline alone.
            guard conexion === c else { return }
            plazoEntera?.cancel()
            plazoEntera = Task { [weak self] in
                await Self.vencer(.seconds(10))
                guard !Task.isCancelled, let self,
                      self.pidiendoEntera == id || self.esperandoSuscrita == id
                else { return }
                c.cancel()
            }
            // Holds `cola` until `conversation_subscribed` (or the connection ends: `soltar`).
            await withCheckedContinuation { (k: CheckedContinuation<Void, Never>) in
                if esperandoSuscrita == id { esperaCola = k } else { k.resume() }
            }
        }
    }

    /// The re-subscription was answered, or the connection ended: the sends behind it may go.
    private func soltarCola() {
        esperandoSuscrita = nil
        let k = esperaCola
        esperaCola = nil
        k?.resume()
    }

    /// The connection ended: nothing waiting on it will be answered.
    private func soltar(_ c: FramedConnection) {
        c.cancel()
        if conexion === c { conexion = nil }
        vigilaActividad = false
        permisos = nil
        // The next connection starts with a whole view.
        incremental = ConversacionIncremental()
        pidiendoEntera = nil
        plazoEntera?.cancel()
        plazoEntera = nil
        soltarCola()
        let fallidos = pendientes
        pendientes.removeAll()
        for (_, t) in plazos { t.cancel() }
        plazos.removeAll()
        for p in fallidos { p.k.resume(throwing: CommandError.noAnswer) }
        if enlace == .viva { enlace = .buscando }
        if olvidoPendiente { vaciar() }
        if olvidoAlertas || olvidoAutomatizaciones { vaciarAlertas() }
        alCambiarAlertas()
        alPerder()
    }

    private func dormir(_ d: Duration) async {
        let t = Task<Void, Never> { try? await Task.sleep(for: d) }
        nap = t
        await withTaskCancellationHandler { await t.value } onCancel: { t.cancel() }
        nap = nil
    }

    /// Waits for a deadline that only counts if the app kept up: woken late, its main thread was
    /// busy and the answer may have arrived unread, so it waits again (three times at most).
    private static func vencer(_ plazo: Duration) async {
        for _ in 0..<3 {
            let fin = ContinuousClock.now + plazo
            // Said, or the system may wake it a tenth of the wait late, which would pass for a busy app.
            try? await Task.sleep(until: fin, tolerance: .milliseconds(10))
            if Task.isCancelled || ContinuousClock.now - fin < .milliseconds(100) { return }
        }
    }

    /// `hello`, then the process that answered is checked again before anything else is sent.
    nonisolated static func saludar(_ c: FramedConnection, _ v: VerificacionPar) async throws {
        try await c.send(WireCodec.encode(WireRequest.hello(WireHello(version: ipcVersion))))
        let respuesta = try WireCodec.decodeResponse(await c.receive())
        try await c.reverificar(v)
        switch respuesta {
        case .hello(let h) where h.version == ipcVersion: return
        case .hello(let h): throw CommandError.versionMismatch(agent: h.version)
        case .refused: throw CommandError.refused
        default: throw CommandError.unexpected
        }
    }

    // MARK: Requests

    /// Sends `request` on the conversation connection and waits for its answer (`refused` is
    /// returned as an answer: what it means depends on the request). `plazo` counts from when the
    /// frame was written, not from when it was queued behind earlier requests.
    func pedir(_ request: WireRequest, plazo: Duration = .seconds(5)) async throws(CommandError) -> WireResponse {
        guard let c = conexion else { throw .agentNotRunning }
        let cuerpo: Data
        do { cuerpo = try WireCodec.encode(request) } catch { throw .unexpected }
        siguienteId += 1
        let id = siguienteId
        do {
            return try await withCheckedThrowingContinuation { (k: CheckedContinuation<WireResponse, any Error>) in
                pendientes.append((id, k))
                let anterior = cola
                cola = Task {
                    await anterior?.value
                    // Answered or failed meanwhile (the connection dropped): nothing to write.
                    guard pendientes.contains(where: { $0.id == id }) else { return }
                    do {
                        try await c.send(cuerpo)
                    } catch {
                        c.cancel()
                        return
                    }
                    guard pendientes.contains(where: { $0.id == id }) else { return }
                    // The deadline: past it the answers' order is lost, so the connection goes.
                    plazos[id] = Task { [weak self] in
                        await Self.vencer(plazo)
                        guard !Task.isCancelled, let self, self.pendientes.contains(where: { $0.id == id }) else { return }
                        c.cancel()
                    }
                }
            }
        } catch let e as CommandError {
            throw e
        } catch {
            throw .noAnswer
        }
    }

    /// Takes the next watch turn: whoever starts a watch takes one first (synchronously, before
    /// any await) and passes it to `vigilarCasa`, so a stop that runs late, after a newer screen
    /// started its own watch, finds the turn moved on and does nothing.
    func nuevoTurnoCasa() -> Int {
        turnoCasa += 1
        return turnoCasa
    }

    /// Starts or stops the home's state on this connection: it has to be this one, subscribed and
    /// signed, because the agent pushes the reads to the connection that asked and closes an idle
    /// one; the watch ends with the connection. Returns the agent's answer (`system_state_watch`
    /// or `action_refused`), `nil` when there was none or when `turno` is no longer the current
    /// one (nothing is sent then). Stopping forgets the last read, before the await, so it never
    /// wipes one that a later start brings in.
    @discardableResult
    func vigilarCasa(_ on: Bool, turno: Int) async -> WireResponse? {
        guard turno == turnoCasa else { return nil }
        vigilando = on
        if !on {
            casa = nil
            casaError = nil
        }
        return try? await pedir(.watchSystemState(WireWatchSystemState(on: on)))
    }

    /// Actividad comes in sight or leaves it: nothing is pushed while nobody looks.
    func mirarActividad(_ on: Bool) {
        guard mirando != on else { return }
        mirando = on
        if vigilaActividad { Task { await pedirActividad(on) } }
    }

    private func pedirActividad(_ on: Bool) async {
        if case .refused? = try? await pedir(.watchActivity(WireWatchActivity(on: on))) { enMarcha = nil }
    }

    /// One request on a connection of its own (`hello` → request → answer → close), for what may
    /// wait on the person (the microphone permission prompt). Does not need the subscription.
    /// `plazo` counts from when the request was written. `enFila` (withdraw, older pages, the
    /// notification device): one at a time, so quick repeated clicks never take more than one of
    /// the agent's `IPC_MAX_CONNS`; the microphone prompt, which waits on the person, goes apart.
    func pedirAparte(_ request: WireRequest, plazo: Duration, enFila: Bool = true) async throws(CommandError) -> WireResponse {
        guard enFila else { return try await aparte(request, plazo: plazo) }
        let quien = cuenta
        if aparteOcupado {
            await withCheckedContinuation { aparteEsperan.append($0) }
        }
        aparteOcupado = true
        defer {
            if aparteEsperan.isEmpty { aparteOcupado = false } else { aparteEsperan.removeFirst().resume() }
        }
        guard cuenta == quien else { throw .noAnswer }
        return try await aparte(request, plazo: plazo)
    }

    private func aparte(_ request: WireRequest, plazo: Duration) async throws(CommandError) -> WireResponse {
        let path = socketPath
        let v = verificacion
        do {
            let c = try await FramedConnection.connect(path: path, verificacion: v)
            defer { c.cancel() }
            try await withDeadline(.seconds(5)) {
                try await Self.saludar(c, v)
                try await c.send(WireCodec.encode(request))
            }
            return try await withDeadline(plazo) {
                while true {
                    switch try WireCodec.decodeResponseTolerante(await c.receive()) {
                    case .event, .status, .conversation, .conversationPatch, .conversations, .conversationGroups, .systemState, .approvals, .activity,
                         .alerts, .automations, .captureLevel, .dictated: continue // never the answer
                    case let answer: return answer
                    }
                }
            }
        } catch let e as CommandError {
            throw e
        } catch LinkError.unavailable {
            throw .agentNotRunning
        } catch LinkError.notOurAgent {
            throw .notOurAgent
        } catch {
            throw .noAnswer
        }
    }
}
