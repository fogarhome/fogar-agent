// A stand-in for fogar-agent's UI socket, for developing and screenshotting Fogar Desktop without
// the Rust agent. It speaks the same frames (FogarWire) and plays scripted states. Synthetic data.
//
//   swift run fogar-standin [--socket PATH (default /tmp/fogar-standin/agent.sock)] [--phase not_paired|connecting|ready|reconnecting|
//       parked_repair|parked_agent_refused|parked_missing_scope|parked_upgrade_client|parked_client_error|stopping]
//       [--version N]
//       [--gateways 0|1|2] [--refuse-login] [--logout-offline] [--peer uid_only|same_signer] [--boot safe] [--old]
//       [--mic granted|denied|not_determined|restricted] [--mic-deny] [--transcriber up|down|degraded]
//       [--tts up|down] [--mic-prompt-secs N] [--no-mic]
//       [--cuenta admin|miembro] [--openclaw up|reconnecting|down] [--casa ok|grande|caida|prohibido]
//       [--permisos muchos] [--lista ready|loading|failed]
//       [--hilo lento|loading|failed]: the history of a conversation opened comes 1.5 s later, or never
//       [--archivos]: a chat with files of every kind to open: images (one of 39 Mpx, one too large), PDFs (one
//       broken, one with password), texts, and some that are not seen inside; and another where Fogar leaves them
//
// Never the real agent's socket: it refuses that path. The app trusts this unsigned stand-in only
// in a debug build started with FOGAR_AGENT_UNSIGNED=1 (see the README).
//
// Sign in as `sito` with password `fogar` (fixed test credentials, synthetic). Other passwords
// script the failures: inseguro insecure_transport, muchos too_many_attempts, lejos unreachable,
// otro not_a_gateway, roto gateway_error, llavero storage_failed, ocupado busy, mal bad_address;
// anything else invalid_credentials. Like the core, an address that is not https://, .ts.net,
// a 100.x tailnet IP or this Mac is needs_secure_address, and signing in while signed in is
// already_signed_in. `--logout-offline`: logout says the gateway did not answer. The password
// is never printed.
// Typed on stdin: a phase name (above) switches the live state; `quit` stops.
//
// Conversations (IPC v7, only for a `same_signer` peer, like the core): three example conversations
// in the list (the oldest untitled, as one started on the web); typed text goes to the open one (or creates one) and gets a scripted reply
// (preparing, thinking, a tool, then the text). A text sent while a turn runs waits («pendiente»)
// and is answered next; «Cancelar» withdraws it, `withdraw` withdraws one, «Enviar ya» cuts the
// turn. Agents `main` (default) and `cocina`; older pages in «Lista de la compra»; the
// notification device switch. Text with «error» ends in an error, «lento» in a
// timeout, «markdown» in a reply with Markdown, «largo» in the same reply, slow (write meanwhile:
// the queue over the box). «archivo <caso>» leaves files in the reply: `imagen`, `pdf`, `varios`, `solo` (no
// text), `pendiente` (two come 4 s later), `falla` (it will not), `errores` (each reason), `ruta` (odd names),
// `muchos` (more than are shown). Dictation works like the agent's (the transcriber is `up`): a scripted take gives
// partials of a phrase, then 5 s later the agent cuts it to review (silence_cut);
// `--transcriber down` shows the microphone without a transcriber. `--mic-deny` answers the
// permission prompt with «no».
// More stdin words: `push` (Fogar writes on its own), `otro <texto>` (another device, «Cocina»,
// writes in the open conversation), `pendientes` (a slow reply and, behind it, a text of mine and
// one of «Cocina» waiting), `solo_lectura` / `escritura` (the account's write scope),
// `archivos lento|offline|timeout|busy|grande|roto|404|409|410 attachment_deleted|502|ok` (how the files of the
// chats come: 8 s late, or not; a status takes the gateway's `detail` after it),
// `mic <state>`, `transcriber <state>`, `tts <state>`, `silencio`, `seguridad`,
// `incompleto <motivo>` (`phrase_lost`, `speech_off`…: the open take, of the chat or of any app, loses words).
//
// The vocabulary (IPC v10): `list_vocabulary`, `add_vocabulary_term`, `add_vocabulary_rule` and
// `delete_vocabulary` work on an in-memory list. `aprende <palabra>` / `aprende <oído> <escrito>`
// makes the gateway learn a word or a rule: it shows as the «Aprendido · Deshacer» notice for 30 s
// (a second `aprende` joins it) and in the list as «aprendida». `vocabulario <motivo>` refuses
// every vocabulary request with that reason (`unsupported`, `person_required`, `too_many_writes`,
// `full`, `conflict`, `invalid`, `missing_scope`, `not_ready`, `busy`); `vocabulario ok` stops that.
//
// The account and the home's state (IPC v9): signed in, the status carries the account «Sito» in
// «Casa de Sito», owner and administrator (`--cuenta miembro`: member, no home's state). An
// administrator's `watch_system_state` gets a synthetic `/system/state` every 2.5 s while ready,
// and OpenClaw (`--openclaw`) shows in the status only while someone watches, like the core.
// `--casa` scripts the reads: `grande` too_large, `caida` unavailable, `prohibido` forbidden (the
// watch stops). On stdin: `cuenta admin|miembro` (losing admin stops the watch with forbidden),
// `openclaw <state>`, `casa <modo>`.
// Timers, reminders and alerts (IPC v20, signed app only): a timer that goes off 30 s after start, a
// longer one, and reminders. Their voice is only its states (loading, playing, ended). On stdin:
// `aviso [texto]` one that rings now, `aviso_callado <texto>` one that only waits in the list,
// `aviso_tarde [texto]` one from yesterday, `aviso_visto` another device sees the first one,
// `encargo|encargo_fijo <done|failed|unconfirmed|waiting|paused|limit> [nombre]` how an order ended,
// on an alert that closes by itself or that stays,
// `avisos no|si` a gateway without them or with them, `avisos lleno|sitio` snoozing is refused
// (limit_reached) or not, `voz_avisos <unavailable|no_voice|failed|ok>` how the next voices go.
// The approvals (IPC v10, signed app only): synthetic requests of every kind (normal, high risk,
// a command cut by the agent, closed in OpenClaw, expired); the first expires 90 s after start.
// `--permisos muchos`: the core's cap, 64 pending, one of them a command several KB long.
import FogarStandinKit
import FogarWire
import Foundation
import Network

struct Options {
    var socket = ProcessInfo.processInfo.environment["FOGAR_AGENT_SOCKET"].flatMap { $0.isEmpty ? nil : $0 }
        ?? "/tmp/fogar-standin/agent.sock"
    var phase = "not_paired"
    var version: UInt32 = ipcVersion
    var gateways = 1
    var refuseLogin = false
    var logoutOffline = false
    var peer = WirePeerCheck.sameSigner
    var boot = "normal"
    /// Plays a pre-S1 core: everything but `hello` and `status` answered `refused`.
    var old = false
    var mic = WireMic.notDetermined
    var micDeny = false
    var transcriber = WireService.up
    var tts = WireService.unknown
    /// How long the «system prompt» takes to answer `request_mic_permission`.
    var micPromptSecs = 0.7
    var noMic = false
    var admin = true
    var openclaw = WireService.up
    var casa = "ok"
    var muchosPermisos = false
    /// `loading` or `failed`: the conversation list never comes.
    var lista = WireListState.ready
    var hilo = ""
    var archivos = false

    init(_ args: [String]) {
        var it = args.dropFirst().makeIterator()
        while let a = it.next() {
            switch a {
            case "--socket": socket = it.next() ?? socket
            case "--phase": phase = it.next() ?? phase
            case "--version": version = UInt32(it.next() ?? "") ?? version
            case "--gateways": gateways = Int(it.next() ?? "") ?? gateways
            case "--refuse-login": refuseLogin = true
            case "--logout-offline": logoutOffline = true
            case "--peer": peer = WirePeerCheck(rawValue: it.next() ?? "") ?? peer
            case "--boot": boot = it.next() ?? boot
            case "--old": old = true
            case "--mic": mic = WireMic(rawValue: it.next() ?? "") ?? mic
            case "--mic-deny": micDeny = true
            case "--transcriber": transcriber = WireService(rawValue: it.next() ?? "") ?? transcriber
            case "--tts": tts = WireService(rawValue: it.next() ?? "") ?? tts
            case "--mic-prompt-secs": micPromptSecs = Double(it.next() ?? "") ?? micPromptSecs
            case "--no-mic": noMic = true
            case "--cuenta": admin = (it.next() ?? "admin") == "admin"
            case "--openclaw": openclaw = WireService(rawValue: it.next() ?? "") ?? openclaw
            case "--casa": casa = it.next() ?? casa
            case "--hilo": hilo = it.next() ?? hilo
            case "--lista": lista = WireListState(rawValue: it.next() ?? "") ?? lista
            case "--archivos": archivos = true
            case "--permisos": muchosPermisos = it.next() == "muchos"
            default: fail("unknown argument \(a)")
            }
        }
    }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("fogar-standin: \(message)\n".utf8))
    exit(2)
}

let greenHouse = WireGateway(
    address: "https://green-house.tail1234.ts.net", name: "green-house", version: "1.29.0", client_name: "Mac de Sito", user: "Sito")

/// The agent's state and its subscribers. Phases follow `LinkState::label` / `LinkPhase`.
actor StandIn {
    let options: Options
    private var link: String
    private var gateway: WireGateway?
    private var subscribers: [ObjectIdentifier: FramedConnection] = [:]
    private var iniciando = false
    private var sim: ConversacionSimulada
    private var conversacion: [Int: Canal] = [:]
    /// Connections subscribed to the list, and the list they were last sent.
    private var listas: [Int: FramedConnection] = [:]
    private var ultimaLista: [WireSummary]?
    /// The last catalogue pushed (v15): sent again only when it changed.
    private var ultimosGrupos: [String]?? = .none
    /// The home's state (IPC v9): the account's admin flag, OpenClaw, the scripted reads, and the
    /// connections that watch it.
    private var admin: Bool
    private var openclaw: WireService
    private var casa: String
    private var vigias: [Int: FramedConnection] = [:]
    private var latido: Task<Void, Never>?
    private let arranque = Date()
    private var pasarela = PasarelaSimulada()
    /// The approvals tray (IPC v10, synthetic) and the connections that watch it.
    private var permisos: PermisosSimulados
    private var vigiasPermisos: [Int: FramedConnection] = [:]
    /// The connections that watch the running turns (v24), and what they were last sent.
    private var vigiasActividad: [Int: FramedConnection] = [:]
    private var ultimaActividad: [WireRunningTurn] = []
    /// The connections that watch the alerts, and what they were last sent.
    private var vigiasAvisos: [Int: FramedConnection] = [:]
    private var ultimosAvisos: AvisosSimulados?
    private var relojAvisos: Task<Void, Never>?

    init(_ options: Options) {
        self.options = options
        admin = options.admin
        openclaw = options.openclaw
        pasarela.poner(openclaw: options.openclaw)
        casa = options.casa
        permisos = PermisosSimulados(admin: options.admin, ahora: Date(), muchos: options.muchosPermisos)
        link = options.phase
        gateway = options.phase == "not_paired" ? nil : greenHouse
        sim = ConversacionSimulada(mic: options.mic, transcriber: options.transcriber, tts: options.tts,
                                   listo: options.phase == "ready", ejemplos: true)
        sim.sinMicro = options.noMic
        if options.archivos { sim.ponerArchivos(); sim.ponerRespuestas() }
        sim.avisos = AvisosSimulados(ejemplosEn: Date())
    }

    /// Every task the stand-in starts, kept until done.
    private var tareas: [Int: Task<Void, Never>] = [:]
    private var siguienteTarea = 0

    /// A number for the next task (stored in `tareas`, forgotten by the task when it ends).
    private func registrar() -> Int {
        siguienteTarea += 1
        return siguienteTarea
    }

    private func olvidar(_ id: Int) { tareas[id] = nil }

    /// Two that are over: one short, one of over an hour.
    private static let cortes = [(26.0, 240), (75, 4_500)].map { horas, secs in
        WireOutage(at_ms: Int((Date().timeIntervalSince1970 - horas * 3600) * 1000), secs: secs)
    }

    var status: WireStatus {
        let phase: WirePhase = switch link {
        case "ready": .ready
        case "connecting", "starting": .connecting
        case "backoff", "backoff_insecure", "reconnecting": .reconnecting
        case "not_paired": .notPaired
        case "stopping", "shutting_down", "stopped": .stopping
        default: .parked
        }
        return WireStatus(
            link: link == "reconnecting" ? "backoff" : link, phase: phase, gateway: gateway,
            sessions: phase == .ready ? 3 : 0, turns_completed: 7,
            boot_mode: options.boot, peer_check: options.peer,
            transcriber: phase == .ready ? sim.transcriber : .unknown, tts: phase == .ready ? sim.tts : .unknown,
            read_only: sim.soloLectura, account: cuenta,
            orchestrator: phase == .ready && admin && !vigias.isEmpty ? openclaw : .unknown,
            outages: gateway == nil ? [] : Self.cortes)
    }

    /// Like the core's `/auth/me`: known while signed in.
    private var cuenta: WireAccount? {
        guard gateway != nil else { return nil }
        return WireAccount(display_name: "Sito", username: "sito", role: admin ? "owner" : "member",
                           home: "Casa de Sito", admin: admin,
                           permissions: admin ? ["house.view", "house.control", "house.open", "house.announce", "chat", "chat.approve", "chat.groups", "chat.delete",
                                                 "people", "roles", "devices", "status", "audit", "settings"]
                               : ["house.view", "house.control", "chat"])
    }

    // MARK: The home's state (IPC v9)

    /// `watch_system_state` from connection `id`: like the core, signed app and administrator only.
    func vigilar(_ on: Bool, conexion id: Int, _ c: FramedConnection) async -> WireResponse {
        guard options.peer == .sameSigner, !options.old else { return soloAppFirmada }
        guard on else {
            if vigias.removeValue(forKey: id) != nil { pararLatido(); await broadcast() }
            return .systemStateWatch(WireWatchSystemState(on: false))
        }
        guard admin, gateway != nil else { return .actionRefused(WireActionRefused(reason: .missingScope)) }
        let nueva = vigias[id] == nil
        vigias[id] = c
        if latido == nil {
            latido = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(2500))
                    await self.empujarCasa()
                }
            }
        }
        if nueva { await broadcast() }
        return .systemStateWatch(WireWatchSystemState(on: true))
    }

    /// The heartbeat runs only while someone watches.
    private func pararLatido() {
        guard vigias.isEmpty else { return }
        latido?.cancel()
        latido = nil
    }

    /// One read to every watcher (only while ready, like the core offline). `forbidden` ends
    /// every watch.
    func empujarCasa() async {
        guard link == "ready", !vigias.isEmpty else { return }
        let lectura = lecturaCasa()
        let push = WireResponse.systemState(lectura)
        let antes = vigias.count
        for (id, c) in vigias {
            do { try await withDeadline(.seconds(2)) { try await c.send(WireCodec.encode(push)) } } catch { vigias[id] = nil }
        }
        if lectura.error == .forbidden { vigias.removeAll() }
        if vigias.count != antes { pararLatido(); await broadcast() } // OpenClaw leaves the status with the last watcher
    }

    // MARK: The approvals (IPC v10)

    /// `watch_approvals` from connection `id`: like the core, signed app only.
    func vigilarPermisos(conexion id: Int, _ c: FramedConnection) -> WireResponse {
        guard options.peer == .sameSigner, !options.old else { return soloAppFirmada }
        vigiasPermisos[id] = c
        return .approvalsSubscribed
    }

    /// `watch_activity` from connection `id`: like the core, signed app only.
    func vigilarActividad(_ on: Bool, conexion id: Int, _ c: FramedConnection) -> WireResponse {
        guard options.peer == .sameSigner, !options.old else { return soloAppFirmada }
        vigiasActividad[id] = on ? c : nil
        return .activityWatch(WireWatchActivity(on: on))
    }

    func vistaActividad() -> WireResponse { .activity(WireRunningTurns(turns: sim.enMarcha)) }

    private func difundirActividad() async {
        guard sim.enMarcha != ultimaActividad else { return }
        ultimaActividad = sim.enMarcha
        for (id, c) in vigiasActividad {
            do { try await enviar(c, vistaActividad()) } catch {
                vigiasActividad[id] = nil
                c.cancel()
            }
        }
    }

    func vistaPermisos() -> WireResponse { .approvals(permisos.vista) }

    /// `answer_approval`: the gateway's rules, then the changed tray to every watcher.
    func contestarPermiso(_ a: WireAnswerApproval) async -> WireResponse {
        guard options.peer == .sameSigner, !options.old else { return soloAppFirmada }
        let o = permisos.contestar(a.id, aprobar: a.approve)
        await difundirPermisos()
        return .approvalAnswered(WireApprovalAnswered(outcome: o))
    }

    /// The latest tray to every watcher (a slow one is dropped, like the core).
    private func difundirPermisos() async {
        let push = WireResponse.approvals(permisos.vista)
        for (id, c) in vigiasPermisos {
            do { try await withDeadline(.seconds(2)) { try await c.send(WireCodec.encode(push)) } } catch {
                vigiasPermisos[id] = nil
                c.cancel()
            }
        }
    }

    private func cambiarAdmin(_ nuevo: Bool) async {
        admin = nuevo
        permisos.admin = nuevo
        await difundirPermisos()
        if !admin, !vigias.isEmpty {
            let push = WireResponse.systemState(WireSystemState(json: nil, error: .forbidden))
            for (_, c) in vigias { try? await withDeadline(.seconds(2)) { try await c.send(WireCodec.encode(push)) } }
            vigias.removeAll()
            pararLatido()
        }
        await broadcast()
    }

    /// A synthetic `/system/state` (the gateway's `_build_state` shape), or the scripted failure.
    private func lecturaCasa() -> WireSystemState {
        switch casa {
        case "grande": return WireSystemState(json: nil, error: .tooLarge)
        case "caida": return WireSystemState(json: nil, error: .unavailable)
        case "prohibido": return WireSystemState(json: nil, error: .forbidden)
        default: break
        }
        func servicio(_ s: WireService, _ proveedor: String?) -> [String: Any] {
            let estado: String
            switch s {
            case .up: estado = "CONNECTED"
            case .reconnecting: estado = "RECONNECTING"
            case .down, .degraded: estado = "DEGRADED"
            case .unknown: estado = "UNKNOWN"
            }
            var d: [String: Any] = ["state": estado, "last_error": NSNull()]
            if s != .up { d["last_error"] = "ConnectError: sin respuesta en 5 s" }
            if let proveedor { d["provider"] = proveedor }
            return d
        }
        let encendido = Date().timeIntervalSince(arranque) + 3 * 3600 + 17 * 60
        // `openclaw down`: it waits for its approval on OpenClaw's machine.
        let acceso: [String: Any] = openclaw == .down
            ? ["pairing": "pending", "approve_command": "openclaw devices approve 7f3a-ejemplo", "scopes": NSNull()]
            : ["pairing": "paired", "scopes": ["operator.read", "operator.write", "operator.admin"]]
        /// `casa vacia`: nobody; `casa llena`: more than fit on the line.
        let sesiones = casa == "vacia" ? [] : Self.sesiones(encendido) + (casa == "llena" ? (1...6).map { Self.sesion("d-9\($0)", "Altavoz de la habitación del fondo a la derecha \($0)", hace: 40 * Double($0)) } : [])
        let cuerpo: [String: Any] = [
            "gateway": ["started_at": ISO8601DateFormatter().string(from: Date(timeIntervalSinceNow: -encendido)),
                        "uptime_s": encendido, "version": "5.2.1", "dashboards": 1] as [String: Any],
            "services": ["orchestrator": servicio(openclaw, nil).merging(acceso) { a, _ in a }, "stt": servicio(sim.transcriber, "whisper"),
                         "tts": servicio(sim.tts, "piper")] as [String: Any],
            "totals": ["sessions_active": sesiones.count, "sessions_opened": 41,
                       "sessions_closed": ["client_disconnect": 21, "idle_timeout": 13, "error": 1],
                       "handshake_rejected": ["invalid_key": 3], "turns": ["normal": 1204, "push": 9],
                       "turn_errors": ["orchestrator_timeout": 2, "turn_cancelled": 1]] as [String: Any],
            "sessions": sesiones,
            "home_assistant": ["connected": true, "ha_version": "2026.11.3",
                               "since": ISO8601DateFormatter().string(from: Date(timeIntervalSinceNow: -26 * 3600)),
                               "tunnel": ["status": "ready"], "device": ["id": "ha-1", "name": "Home Assistant"]] as [String: Any],
        ]
        let datos = (try? JSONSerialization.data(withJSONObject: cuerpo)) ?? Data("{}".utf8)
        return WireSystemState(json: String(decoding: datos, as: UTF8.self), error: nil)
    }

    /// The ids are those of `DispositivosSimulados`, except the last: a device of unknown type.
    private static func sesiones(_ encendido: Double) -> [[String: Any]] {
        let ciclo = encendido.truncatingRemainder(dividingBy: 40)
        return [sesion("d-1", "Altavoz de la cocina", salida: ["audio", "text"], hace: 11_520, turno: ("normal", 4 + ciclo), turnos: 34, tiempos: (820, 240, 3200)),
                sesion("d-2", "Pantalla del salón", salida: ["audio", "text"], hace: 9_800, turnos: 12, tiempos: (1140, 310, 5480)),
                sesion("d-4", "MacBook Air de Sito", hace: 4_300, turnos: 7, tiempos: (690, nil, nil)),
                sesion("d-6", "Teléfono de Marta", salida: ["audio"], hace: 610, turno: ("push", 1 + ciclo), turnos: 1),
                sesion("d-90", "Reloj de la entrada", salida: ["status"], hace: 45)]
    }

    private static func sesion(_ id: String, _ nombre: String, salida: [String] = ["text"], hace: Double, turno: (String, Double)? = nil, turnos: Int = 0,
                               tiempos: (Double?, Double?, Double?) = (nil, nil, nil)) -> [String: Any] {
        ["session_id": "s-\(id)", "client_id": id, "client_name": nombre, "input_mode": salida.contains("audio") ? "audio" : "text", "output_mode": salida,
         "age_s": hace, "turn": ["kind": turno?.0 ?? "idle", "since_s": turno?.1 ?? 0] as [String: Any], "turn_count": turnos,
         "last_latencies": ["llm_first_token_ms": tiempos.0 ?? NSNull(), "tts_first_chunk_ms": tiempos.1 ?? NSNull(), "turn_e2e_ms": tiempos.2 ?? NSNull()] as [String: Any]]
    }

    func set(link: String) async {
        self.link = link
        if link == "not_paired" { gateway = nil } else if gateway == nil { gateway = greenHouse }
        sim.listo = link == "ready"
        await broadcast()
        await difundir()
    }

    // MARK: The gateway's settings and house (`gateway_call`)

    var puedePasar: Bool { options.peer == .sameSigner && !options.old && link == "ready" && pasarela.fallo == nil }

    func pasar(_ g: WireGatewayCall) async -> [WireResponse] {
        guard options.peer == .sameSigner, !options.old else { return [soloAppFirmada] }
        guard link == "ready" else { return [.gatewayFailed(WireGatewayFailed(reason: .offline))] }
        if pasarela.fallo == "lento" { try? await Task.sleep(for: .seconds(3)) }
        switch g.op {
        case .archivedConversations where pasarela.fallo == nil:
            let filas = sim.archivadas.map { c -> [String: Any] in
                ["id": c.id, "title": c.title ?? NSNull() as Any, "last_turn_at": c.last_turn_at ?? NSNull() as Any,
                 "group": c.group ?? NSNull() as Any, "owner_user_id": c.private ? "u-1" : NSNull() as Any, "archived": true]
            }
            return PasarelaSimulada.partes(RespuestaSimulada(200, filas))
        case .conversationArchive where pasarela.fallo == nil, .conversationUnarchive where pasarela.fallo == nil:
            let hay = sim.archivar(g.id ?? "", g.op == .conversationArchive)
            await difundir()
            return PasarelaSimulada.partes(hay ? RespuestaSimulada(204) : .error(404, "conversation_not_found"))
        case .conversationCreate where pasarela.fallo == nil:
            let id = sim.crearVacio()
            await difundir()
            return PasarelaSimulada.partes(RespuestaSimulada(201, ["id": id]))
        case .messageSend where pasarela.fallo == nil:
            let cuerpo = g.body.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
            let r = sim.enviarArchivos(cuerpo, en: g.id ?? "")
            await difundir()
            if let t = r.texto, r.entregado, let en = g.id { responder(a: t.isEmpty ? "tus archivos" : t, en: en) }
            return PasarelaSimulada.partes(r.0)
        case .messageFile where pasarela.fallo == nil || pasarela.fallo == "lento":
            if sim.falloArchivos == "lento" { try? await Task.sleep(for: .seconds(8)) }
            return sim.pedirArchivo(g.sub)
        case .conversationDelete where pasarela.fallo == nil:
            let hay = sim.eliminar(g.id ?? "")
            await difundir()
            return PasarelaSimulada.partes(hay ? RespuestaSimulada(204) : .error(404, "Conversation not found"))
        default: return pasarela.contestar(g)
        }
    }

    /// What each open house stream has yet to be sent: every one gets every change, like the gateway's.
    private var porMandar: [UUID: String] = [:]
    func aperturaCasa(_ id: UUID) -> String { porMandar[id] = ""; return pasarela.apertura() }
    func latidoCasa(_ id: UUID) -> String? {
        if let t = pasarela.latido() { for k in porMandar.keys { porMandar[k]! += t } }
        defer { porMandar[id] = "" }
        return porMandar[id].flatMap { $0.isEmpty ? nil : $0 }
    }
    func cierraCasa(_ id: UUID) { porMandar[id] = nil }

    func subscribe(_ c: FramedConnection) { subscribers[ObjectIdentifier(c)] = c }
    func drop(_ c: FramedConnection) { subscribers[ObjectIdentifier(c)] = nil }

    private func broadcast() async {
        let event = WireResponse.event(status)
        for (id, c) in subscribers {
            do { try await c.send(WireCodec.encode(event)) } catch { subscribers[id] = nil }
        }
    }

    func answer(_ request: WireRequest) async -> WireResponse {
        if options.old {
            switch request {
            case .hello, .status: break
            default: return .refused(WireRefused(reason: "not implemented yet"))
            }
        }
        switch request {
        case .hello: return .hello(WireHello(version: options.version))
        case .status: return .status(status)
        case .subscribe: return .subscribed
        case .discover:
            try? await Task.sleep(for: .milliseconds(800))
            let all = [
                WireCandidate(address: "https://green-house.tail1234.ts.net", name: "green-house", version: "1.29.0"),
                WireCandidate(address: "http://100.64.0.21:8004", name: "estudio", version: "1.28.2"),
            ]
            return .discovered(WireDiscovered(gateways: Array(all.prefix(max(0, options.gateways)))))
        case .login(let l):
            // Like the core: login/logout only for a verified same-signer peer.
            if options.refuseLogin || options.peer == .uidOnly { return .refused(WireRefused(reason: "needs the signed Fogar app")) }
            if iniciando { return .loginFailed(WireLoginFailed(reason: .busy)) }
            if link != "not_paired" { return .loginFailed(WireLoginFailed(reason: .alreadySignedIn)) }
            let usuario = l.username.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !usuario.isEmpty, !l.password.isEmpty else { return .loginFailed(WireLoginFailed(reason: .badCredentialsInput)) }
            guard Self.direccionSegura(l.address) else { return .loginFailed(WireLoginFailed(reason: .needsSecureAddress)) }
            iniciando = true
            try? await Task.sleep(for: .milliseconds(1200))
            iniciando = false
            let failure: WireLoginFailure? = switch l.password {
            case "fogar": usuario == "sito" ? nil : .invalidCredentials
            case "inseguro": .insecureTransport
            case "muchos": .tooManyAttempts
            case "lejos": .unreachable
            case "otro": .notAGateway
            case "roto": .gatewayError
            case "provisional":
                switch l.new_password {
                case nil: .passwordChangeRequired
                case l.password: .passwordUnchanged
                default: nil
                }
            case "antigua": .passwordChangeOnDevice
            case "llavero": .storageFailed
            case "ocupado": .busy
            case "mal": .badAddress
            default: .invalidCredentials
            }
            if let failure { return .loginFailed(WireLoginFailed(reason: failure)) }
            gateway = greenHouse
            await set(link: "connecting")
            Task {
                try? await Task.sleep(for: .milliseconds(1500))
                await self.set(link: "ready")
            }
            return .loggedIn(greenHouse)
        case .logout:
            if options.refuseLogin || options.peer == .uidOnly { return .refused(WireRefused(reason: "needs the signed Fogar app")) }
            await set(link: "not_paired")
            return .loggedOut(WireLoggedOut(gateway_reached: !options.logoutOffline))
        case .reconnect:
            // Like the core: signed peers only, and only from a pause the person can settle.
            if options.refuseLogin || options.peer == .uidOnly { return .refused(WireRefused(reason: "peer not allowed to reconnect")) }
            guard link == "parked_missing_scope" || link == "parked_agent_refused" || link == "parked_upgrade_client" else {
                return .refused(WireRefused(reason: "nothing to reconnect"))
            }
            await set(link: "connecting")
            Task {
                try? await Task.sleep(for: .milliseconds(1500))
                await self.set(link: "ready")
            }
            return .reconnecting
        case .subscribeConversation, .sendText, .captureStart, .captureEnd, .setCaptureMode, .cancelTurn,
             .requestMicPermission, .listConversations, .openConversation, .newConversation,
             .withdraw, .loadOlder, .setNotifyDevice, .listen, .stopListening, .watchSystemState,
             .watchApprovals, .answerApproval,
             .listVocabulary, .addVocabularyTerm, .addVocabularyRule, .deleteVocabulary, .stepIo,
             .createGroup, .moveToGroup, .renameGroup, .deleteGroup, .askGithubState,
             .watchAlerts, .alertShown, .listenAlert, .alertSeen, .snoozeAlert, .cancelAutomation, .continueOrder,
             .gatewayCall, .gatewayBody, .watchActivity:
            // Like the core: the conversation is strictly for the signed app (no dev opt-in);
            // `serve` sends these to `conversar` before they get here. The approvals (v10) are
            // served by `serve` before this too (signed app only).
            return .refused(WireRefused(reason: "needs the signed Fogar app"))
        }
    }

    /// The requests `conversar` answers (strictly for the signed app).
    static func esDeConversacion(_ r: WireRequest) -> Bool {
        switch r {
        case .subscribeConversation, .sendText, .captureStart, .captureEnd, .setCaptureMode, .cancelTurn,
             .requestMicPermission, .listConversations, .openConversation, .newConversation, .withdraw, .loadOlder, .setNotifyDevice,
             .listen, .stopListening, .listVocabulary, .addVocabularyTerm, .addVocabularyRule, .deleteVocabulary, .stepIo,
             .createGroup, .moveToGroup, .renameGroup, .deleteGroup, .askGithubState,
             .alertShown, .listenAlert, .alertSeen, .snoozeAlert, .cancelAutomation, .continueOrder: true
        default: false
        }
    }

    /// The core's option-B check, simplified: https, a .ts.net name or a 100.x tailnet IP. Not this
    /// Mac: the agent refuses loopback unless built with its development switch.
    // shortcut: the core also asks Tailscale whether a 100.x address is a peer; the stand-in trusts it.
    static func direccionSegura(_ address: String) -> Bool {
        if address.hasPrefix("https://") { return true }
        let sinEsquema = address.hasPrefix("http://") ? String(address.dropFirst(7)) : address
        let host = sinEsquema.split(separator: ":").first.map(String.init) ?? ""
        return host.hasSuffix(".ts.net") || host.hasPrefix("100.")
    }

    // MARK: Conversations (IPC v7)

    /// A conversation request from connection `id` (`suscrita`: it sent `subscribe_conversation`).
    /// Like the core, the view that changed is pushed AFTER the answer (`serve` calls `difundir`).
    func conversar(_ request: WireRequest, conexion id: Int, suscrita: Bool) async -> WireResponse {
        guard options.peer == .sameSigner, !options.old else { return soloAppFirmada }
        let respuesta: WireResponse
        switch request {
        case .subscribeConversation:
            return .conversationSubscribed // the view follows from `serve`
        case .listConversations:
            return .listSubscribed // the list follows from `serve`
        case .openConversation(let o):
            respuesta = sim.abrir(o.id)
            if !options.hilo.isEmpty {
                sim.carga = options.hilo == "failed" ? .failed : .loading
                if options.hilo == "lento" { Task { await llegaHilo(o.id) } }
            }
        case .newConversation(let n):
            respuesta = sim.nueva(agente: n.agent)
        case .sendText(let t):
            let r = sim.enviarTexto(t.text, interrumpir: t.interrupt == true)
            respuesta = r.respuesta
            // «Enviar ya»: a text that waited behind the cut turn goes first, as in the gateway.
            if let en = r.en, let s = r.siguiente { responder(a: s, en: en) }
            if let en = r.en, r.entregado { responder(a: t.text, en: en) }
        case .withdraw(let w):
            respuesta = sim.quitar(w.message_id)
        case .loadOlder(let l):
            try? await Task.sleep(for: .milliseconds(600)) // the gateway call
            respuesta = sim.masAntiguos(antes: l.before)
        case .setNotifyDevice(let s):
            try? await Task.sleep(for: .milliseconds(400))
            respuesta = sim.avisos(s.on)
        // Not played here: the app never changes a take's mode, nor starts one that sends.
        case .setCaptureMode:
            respuesta = .refused(WireRefused(reason: "the stand-in does not change a take's mode"))
        case .captureStart(let c):
            respuesta = sim.empezarToma(conexion: id, suscrita: suscrita, sistema: c.then == .deliver)
            if case .captureStarted = respuesta { escuchar(c, conexion: id) }
        case .captureEnd(let e):
            let (r, enviar) = sim.terminarToma(e.then, conexion: id)
            respuesta = r
            if e.then == .deliver, let enviar {
                entregar(enviar, a: id)
            } else if let enviar { // Like the core's take: a sent transcript is typed text.
                let r = sim.enviarTexto(enviar)
                if let en = r.en, r.entregado { responder(a: enviar, en: en) }
            }
        case .listen(let l):
            respuesta = sim.escuchar(l, conexion: id)
            if sim.escucha?.state == .loading { simularVoz() }
        case .stopListening:
            respuesta = sim.pararEscucha()
        case .alertShown(let a):
            respuesta = sim.avisoVisto(a.id, conexion: id, ahora: Date())
            simularVozAviso()
        case .listenAlert(let a):
            respuesta = sim.escucharAviso(a.id, conexion: id)
            simularVozAviso()
        case .alertSeen, .snoozeAlert, .cancelAutomation, .continueOrder:
            try? await Task.sleep(for: .milliseconds(300)) // the gateway call
            respuesta = sim.zanjarAviso(request, ahora: Date())
        case .stepIo(let p):
            respuesta = sim.entradaSalida(p.turn, p.step)
        case .cancelTurn:
            respuesta = sim.cancelar()
        // The vocabulary: one gateway call each in the core.
        case .listVocabulary(let l):
            try? await Task.sleep(for: .milliseconds(400))
            respuesta = sim.listarVocabulario(l.kind)
        case .addVocabularyTerm(let t):
            try? await Task.sleep(for: .milliseconds(300))
            respuesta = sim.anadirPalabra(t.term)
        case .addVocabularyRule(let r):
            try? await Task.sleep(for: .milliseconds(300))
            respuesta = sim.anadirRegla(from: r.from, to: r.to)
        case .deleteVocabulary(let d):
            try? await Task.sleep(for: .milliseconds(300))
            respuesta = sim.borrarVocabulario(d.kind, id: d.id)
        // Groups (v15): one gateway call each in the core; the list and the catalogue follow.
        case .createGroup(let g):
            try? await Task.sleep(for: .milliseconds(300))
            respuesta = sim.crearGrupo(g.name)
        case .moveToGroup(let m):
            try? await Task.sleep(for: .milliseconds(300))
            respuesta = sim.moverAGrupo(m.id, m.group)
        case .renameGroup(let r):
            try? await Task.sleep(for: .milliseconds(300))
            sim.admin = admin
            respuesta = sim.renombrarGrupo(r.name, a: r.to)
        case .deleteGroup(let g):
            try? await Task.sleep(for: .milliseconds(300))
            sim.admin = admin
            respuesta = sim.borrarGrupo(g.name)
        case .askGithubState(let l):
            // The gateway's answer, made up: the number picks the state (…0 none, as private).
            try? await Task.sleep(for: .milliseconds(300))
            let estados: [WireGithubState?] = [nil, .open, .draft, .merged, .closed]
            respuesta = .githubState(WireGithubStateIs(state: l.pull ? estados[Int(l.number % 5)] : nil))
        case .requestMicPermission:
            try? await Task.sleep(for: .seconds(options.micPromptSecs)) // the system prompt
            respuesta = sim.pedirPermiso(concede: !options.micDeny)
        default:
            return .refused(WireRefused(reason: "unsupported request"))
        }
        return respuesta
    }

    /// A conversation subscriber and what it was last sent: whole views and patches, like the core.
    private final class Canal {
        let c: FramedConnection
        var envio = EnvioPorPartes()
        var enviando = false
        init(_ c: FramedConnection) { self.c = c }
    }

    /// Before `conversation_subscribed` goes out: no view of the old numbering may follow it.
    func callar(_ id: Int) { conversacion[id] = nil }

    func suscribirConversacion(_ id: Int, _ c: FramedConnection) async {
        conversacion[id] = Canal(c)
        await emitir(id)
    }

    /// The latest view to one subscriber. One sender per connection: `difundir` overlaps itself, and
    /// patches sent out of order would not apply. A slow one is dropped, like the core.
    private func emitir(_ id: Int) async {
        guard let canal = conversacion[id], !canal.enviando else { return }
        canal.enviando = true
        defer { canal.enviando = false }
        while conversacion[id] === canal, let t = canal.envio.trama(sim.vista) {
            do { try await withDeadline(.seconds(2)) { [c = canal.c] in try await c.send(WireCodec.encode(t)) } } catch {
                guard conversacion[id] === canal else { return }
                conversacion[id] = nil
                canal.c.cancel()
                sim.conexionPerdida(id)
            }
        }
    }

    func suscribirLista(_ id: Int, _ c: FramedConnection) -> WireResponse {
        listas[id] = c
        return .conversations(WireConversations(conversations: options.lista == .ready ? sim.lista : [], state: options.lista))
    }

    /// `--hilo lento`: the history of `id` comes, if it is still the open one.
    private func llegaHilo(_ id: String) async {
        try? await Task.sleep(for: .seconds(1.5))
        guard sim.abierta == id else { return }
        sim.carga = .ready
        await difundir()
    }

    /// The catalogue, sent before the first list like the core does.
    func catalogo() -> WireResponse {
        .conversationGroups(WireConversationGroups(groups: sim.grupos))
    }

    func soltar(_ id: Int) async {
        conversacion[id] = nil
        listas[id] = nil
        vigiasPermisos[id] = nil
        vigiasActividad[id] = nil
        vigiasAvisos[id] = nil
        if vigias.removeValue(forKey: id) != nil { pararLatido(); await broadcast() }
        sim.conexionPerdida(id)
        await difundir()
    }

    /// Latest view to every conversation subscriber, and the list when it changed (a slow one is
    /// dropped, like the core).
    func difundir() async {
        for id in Array(conversacion.keys) { await emitir(id) }
        await difundirAvisos()
        await difundirActividad()
        var cambios: [WireResponse] = []
        if sim.grupos != ultimosGrupos {
            ultimosGrupos = sim.grupos
            cambios.append(catalogo())
        }
        if sim.lista != ultimaLista {
            ultimaLista = sim.lista
            cambios.append(.conversations(WireConversations(conversations: options.lista == .ready ? sim.lista : [], state: options.lista)))
        }
        for push in cambios {
            for (id, c) in listas {
                do { try await withDeadline(.seconds(2)) { try await c.send(WireCodec.encode(push)) } } catch {
                    listas[id] = nil
                    c.cancel()
                }
            }
        }
    }

    // MARK: The alerts (IPC v20)

    /// `watch_alerts` from connection `id`: like the core, signed app only.
    func vigilarAvisos(conexion id: Int, _ c: FramedConnection) -> WireResponse {
        guard options.peer == .sameSigner, !options.old else { return soloAppFirmada }
        vigiasAvisos[id] = c
        ponerRelojAvisos()
        return .alertsSubscribed
    }

    func vistaAvisos() -> [WireResponse] {
        [.alerts(sim.avisos.vistaAlertas), .automations(sim.avisos.vistaAutomatizaciones)]
    }

    /// Both views to every watcher when something changed (a slow one is dropped, like the core).
    private func difundirAvisos() async {
        guard sim.avisos != ultimosAvisos else { return }
        ultimosAvisos = sim.avisos
        ponerRelojAvisos()
        for push in vistaAvisos() {
            for (id, c) in vigiasAvisos {
                do { try await withDeadline(.seconds(2)) { try await c.send(WireCodec.encode(push)) } } catch {
                    vigiasAvisos[id] = nil
                    c.cancel()
                }
            }
        }
    }

    /// One sleep until the next one is due.
    private func ponerRelojAvisos() {
        relojAvisos?.cancel()
        guard let ms = sim.avisos.siguienteMs else { return }
        relojAvisos = Task {
            try? await Task.sleep(for: .seconds(max(0, Double(ms) / 1000 - Date().timeIntervalSince1970)))
            guard !Task.isCancelled else { return }
            await cambiar { $0.avisos.vencer(ahora: Date()) }
        }
    }

    /// The voice of an alert (no sound): loading for a moment, playing for ~3 s, then nothing.
    private func simularVozAviso() {
        guard let id = sim.avisos.cargando else { return }
        let n = registrar()
        tareas[n] = Task {
            defer { olvidar(n) }
            try? await Task.sleep(for: .milliseconds(700))
            guard sim.avisos.cargando == id else { return }
            await cambiar { $0.avisos.sonar() }
            try? await Task.sleep(for: .seconds(3))
            guard sim.avisos.sonando == id else { return }
            await cambiar { $0.avisos.callar() }
        }
    }

    private func cambiar(_ f: (inout ConversacionSimulada) -> Void) async {
        f(&sim)
        await difundir()
    }

    /// The scripted reply to a text delivered in `conv` (`por`: the device that sent it, `nil` =
    /// this Mac): preparing, thinking, a tool, then the words. The next pending text follows.
    private func responder(a texto: String, en conv: String, push: Bool = false, por nombre: String? = nil) {
        let n = registrar()
        tareas[n] = Task {
            defer { olvidar(n) }
            try? await Task.sleep(for: .milliseconds(push ? 0 : 400))
            var abierto = ""
            await cambiar {
                abierto = $0.abrirTurno(source: push ? .push : .mine, en: conv, por: nombre)
                $0.inicios[abierto] = Int(Date().timeIntervalSince1970 * 1000)
            }
            let id = abierto
            let minusculas = texto.lowercased()
            let caso = push ? nil : CasoArchivos(pedido: texto)
            if !push {
                try? await Task.sleep(for: .milliseconds(600))
                guard sigueAbierto(id) else { return }
                await cambiar { $0.progreso(id, .thinking) }
                try? await Task.sleep(for: .milliseconds(900))
                guard sigueAbierto(id) else { return }
                await cambiar {
                    $0.progreso(id, .tool, herramienta: "ha_call_service")
                    $0.paso(id, 1, .running, nombre: "ha_call_service", detalle: "light.turn_on · salón",
                            entrada: #"{"entity_id": "light.salon", "brightness_pct": 60}"#)
                }
                try? await Task.sleep(for: .milliseconds(1000))
            }
            // «error»: the step never ends (shown «sin terminar»).
            if minusculas.contains("error"), caso == nil { await terminar(id, en: conv, .error, codigo: "upstream_unavailable"); return }
            if !push {
                await cambiar { $0.paso(id, 1, caso == nil && minusculas.contains("falla") ? .failed : .done, ms: 1000,
                                        salida: #"[{"entity_id": "light.salon", "state": "on"}]"#) }
            }
            if minusculas.contains("lento") { await terminar(id, en: conv, .timeout); return }
            let respuesta = caso?.respuesta.texto ?? (push ? "Te recuerdo que a las 19:00 tienes que sacar la ropa de la lavadora."
                : minusculas.contains("markdown") || minusculas.contains("largo") ? Self.respuestaMarkdown
                : minusculas.contains("luz") ? "Hecho: he encendido la luz del salón al 60 %. ¿Quieres que la baje más tarde?"
                : "Aquí tienes una respuesta de prueba del agente sustituto. Llega por trozos, como la del gateway, para ver cómo se va escribiendo en la conversación.")
            // «largo»: a slow reply, to write meanwhile and see the queue over the box.
            let pausa = minusculas.contains("largo") ? 350 : 70
            var primero = true
            for palabra in respuesta.split(separator: " ") {
                guard sigueAbierto(id) else { return }
                await cambiar { $0.texto(id, primero ? String(palabra) : " " + palabra) }
                primero = false
                try? await Task.sleep(for: .milliseconds(pausa))
            }
            if let caso { sim.entregar(id, caso) } // with the end of the turn
            await terminar(id, en: conv, .done)
            guard caso == .pendiente || caso == .falla else { return }
            try? await Task.sleep(for: .seconds(4))
            await cambiar { $0.llegan(id) }
        }
    }

    /// A reply with the Markdown a model writes (bold, italic, code, a heading, lists, a web link
    /// and one that is not web). Single spaces only: the reply is streamed word by word.
    static let respuestaMarkdown = """
        Hecho. Te resumo lo de **esta noche**:
        ## Luces
        - Salón al *60 %*
        - Pasillo **apagado**
        ## Para mañana
        1. Sacar la ropa de la lavadora a las `19:00`
        2. Mirar el tiempo en [la previsión](https://example.com/tiempo)
        Este [enlace](ftp://example.com/x) no es web: sale como texto. Si quieres que cambie algo, dímelo.
        """

    /// `turn_end`; a text that waited behind it is delivered and answered.
    private func terminar(_ id: String, en conv: String, _ o: WireOutcome, codigo: String? = nil) async {
        var siguiente: String?
        await cambiar { siguiente = $0.cerrar(id, o, codigo: codigo) }
        if let siguiente { responder(a: siguiente, en: conv) }
    }

    private func sigueAbierto(_ id: String) -> Bool { sim.turno(id)?.outcome == nil }

    /// The voice of a reply (no sound): loading for a moment, playing for ~2 s, then nothing. A
    /// later listen or a stop wins (the state no longer matches).
    // shortcut: listening to the SAME reply again mid-way is not told apart (the older timer may end
    // it early); fine for trying the UI, use a per-listen counter if a test ever needs it.
    private func simularVoz() {
        let n = registrar()
        let pedida = sim.escucha
        tareas[n] = Task {
            defer { olvidar(n) }
            try? await Task.sleep(for: .milliseconds(700))
            guard sim.escucha == pedida else { return }
            await cambiar { $0.sonar() }
            let sonando = sim.escucha
            try? await Task.sleep(for: .seconds(2))
            guard sim.escucha == sonando else { return }
            await cambiar { $0.acabarEscucha() }
        }
    }

    /// A take: partials of a scripted phrase, then nothing (the agent cuts to review after 5 s).
    /// A dictation from any app (`deliver`): the owner alone gets the levels and the words.
    private func escuchar(_ toma: WireCaptureStart, conexion id: Int) {
        let n = registrar()
        tareas[n] = Task {
            defer { olvidar(n) }
            let frase = "Enciende la luz del salón y bájala al sesenta por ciento"
            var dicho = ""
            for palabra in frase.split(separator: " ") {
                for _ in 0..<5 { // ~13 levels a second, like the core's cap of 15
                    try? await Task.sleep(for: .milliseconds(76))
                    guard sim.tomaDe == id else { return }
                    await empujar(.captureLevel(WireCaptureLevel(level: .random(in: 40...255))), a: id)
                }
                guard sim.activity == .recording else { return }
                dicho += (dicho.isEmpty ? "" : " ") + palabra
                let parcial = dicho
                await cambiar { $0.parcial(parcial) }
            }
            if case .auto(let a) = toma.mode {
                try? await Task.sleep(for: .milliseconds(Int(a.silence_ms)))
                guard sim.tomaDe == id else { return }
                let (_, texto) = sim.terminarToma(.deliver, conexion: id)
                await difundir()
                if let texto { entregar(texto, a: id) }
                return
            }
            guard toma.then != .deliver else { return } // a pause does not end a held or hands-free one
            try? await Task.sleep(for: .seconds(5))
            if sim.activity == .recording, sim.live == dicho { await cambiar { $0.cortarToma(.silenceCut) } }
        }
    }

    /// The dictation's words, once «transcribed», to the connection that dictated; then the view.
    private func entregar(_ texto: String, a id: Int, incompleto: WireIncompleteReason? = nil) {
        let n = registrar()
        tareas[n] = Task {
            defer { olvidar(n) }
            try? await Task.sleep(for: .milliseconds(600))
            await empujar(.dictated(WireDictated(text: texto, partial: incompleto != nil, incomplete: incompleto)), a: id)
            await cambiar { $0.entregada() }
        }
    }

    private func empujar(_ r: WireResponse, a id: Int) async {
        guard let c = conversacion[id]?.c else { return }
        try? await withDeadline(.seconds(2)) { try await c.send(WireCodec.encode(r)) }
    }

    /// Like the core: the learned notice is gone 30 s after the last event (a later one restarts it).
    private func olvidarAprendidoEn30s() {
        let n = registrar()
        let vista = sim.aprendido
        tareas[n] = Task {
            defer { olvidar(n) }
            try? await Task.sleep(for: .seconds(30))
            guard sim.aprendido == vista else { return }
            await cambiar { $0.olvidarAprendido() }
        }
    }

    private func resto(_ palabras: [String]) -> String? {
        palabras.count > 1 ? palabras.dropFirst().joined(separator: " ") : nil
    }

    /// A word typed on the stand-in's stdin. Returns false when it is not a conversation word.
    func orden(_ palabras: [String]) async -> Bool {
        switch (palabras.first ?? "", palabras.dropFirst().first) {
        case ("push", _):
            guard let conv = sim.abierta ?? sim.lista.first?.id else { return true }
            responder(a: "", en: conv, push: true)
        case ("otro", _):
            guard let conv = sim.abierta ?? sim.lista.first?.id else { return true }
            let texto = palabras.dropFirst().joined(separator: " ")
            var entregado = false
            await cambiar { entregado = $0.mensaje(texto.isEmpty ? "¿Qué tiempo hace?" : texto, en: conv, mio: false, de: "Cocina") }
            if entregado { responder(a: texto, en: conv, por: "Cocina") }
        case ("pendientes", _):
            // A slow reply in the open conversation and, behind it, one text of mine and one of
            // «Cocina» waiting: the queue over the box, with «Enviar ya» and «Quitar».
            guard let conv = sim.abierta ?? sim.lista.first?.id else { return true }
            if sim.turnoAbierto(en: conv) == nil {
                responder(a: "largo", en: conv)
                try? await Task.sleep(for: .milliseconds(500))
            }
            await cambiar {
                $0.mensaje("Y después apaga la luz del pasillo", en: conv, mio: true, de: nil, esperar: true)
                $0.mensaje("¿Qué tiempo hará mañana en Lugo? Lo pregunto para saber si tiendo la ropa fuera o dentro",
                           en: conv, mio: false, de: "Cocina", esperar: true)
            }
        case ("solo_lectura", _): await cambiar { $0.soloLectura = true }; await broadcast()
        case ("escritura", _): await cambiar { $0.soloLectura = false }; await broadcast()
        case ("mic", let e?): await cambiar { $0.mic = WireMic(rawValue: e) ?? $0.mic }
        case ("transcriber", let e?): await cambiar { $0.transcriber = WireService(rawValue: e) ?? $0.transcriber }; await broadcast()
        case ("tts", let e?): await cambiar { $0.tts = WireService(rawValue: e) ?? $0.tts }; await broadcast()
        case ("silencio", _): await cambiar { $0.cortarToma(.silenceCut) }
        case ("seguridad", _): await cambiar { $0.cortarToma(.safetyCut) }
        case ("incompleto", let e?):
            guard let motivo = WireIncompleteReason(rawValue: e) else {
                FileHandle.standardError.write(Data("fogar-standin: unknown reason \(e)\n".utf8))
                return true
            }
            if sim.deSistema, let id = sim.tomaDe {
                let (_, texto) = sim.terminarToma(.deliver, conexion: id)
                await difundir()
                entregar(texto ?? "", a: id, incompleto: motivo)
            } else {
                let hay = !sim.live.isEmpty
                await cambiar { $0.cortarToma(.incomplete(WireIncomplete(reason: motivo, has_text: hay))) }
            }
        // `gateway 403|409|offline|timeout|busy|lento`: every settings and house call; `gateway ok`, back.
        case ("gateway", let e?): pasarela.fallo = e == "ok" ? nil : String(e)
        case ("archivos", let e?): sim.falloArchivos = e == "ok" ? nil : palabras.dropFirst().joined(separator: " ")
        case ("aprende", let primera?):
            // `aprende main` learns a word; `aprende mina main` a rule (heard → written).
            let resto = palabras.dropFirst(2).joined(separator: " ")
            var aprendido = false
            await cambiar { aprendido = $0.aprender(String(primera), regla: resto.isEmpty ? nil : resto) }
            if aprendido { olvidarAprendidoEn30s() } else { print("fogar-standin: already in the vocabulary, nothing learned") }
        case ("vocabulario", let e?):
            // `vocabulario unsupported|person_required|too_many_writes|full|conflict|invalid|missing_scope|not_ready|busy`
            // refuses every vocabulary request that way; `vocabulario ok` answers for real again.
            guard e == "ok" || WireVocabularyFailure(rawValue: e) != nil else {
                FileHandle.standardError.write(Data("fogar-standin: unknown vocabulary reason \(e) (or `vocabulario ok`)\n".utf8))
                return true
            }
            await cambiar { $0.vocabularioRechaza = WireVocabularyFailure(rawValue: e) }
        case ("aviso", _):
            await cambiar { $0.avisos.avisar(resto(palabras), ahora: Date()) }
        case ("aviso_callado", _):
            await cambiar { $0.avisos.avisar(resto(palabras), suena: false, ahora: Date()) }
        case ("aviso_tarde", _):
            await cambiar { $0.avisos.avisar(resto(palabras), hace: 86_400, ahora: Date()) }
        case ("encargo", let e?), ("encargo_fijo", let e?):
            let nombre = palabras.dropFirst(2).joined(separator: " ")
            await cambiar {
                $0.avisos.encargar(nombre.isEmpty ? "Correo de la mañana" : nombre, WireOrderOutcome(rawValue: e),
                                   fijo: palabras[0] == "encargo_fijo", ahora: Date())
            }
        case ("aviso_visto", _):
            await cambiar { s in if let a = s.avisos.alertas.first { s.avisos.visto(a.id) } }
        case ("avisos", let e?):
            await cambiar { s in
                switch e {
                case "no": s.avisos.disponible = false
                case "si": s.avisos.disponible = true
                case "lleno": s.avisos.lleno = true
                default: s.avisos.lleno = false
                }
            }
        case ("voz_avisos", let e?):
            await cambiar { $0.avisos.fallaVoz = WireListenState(rawValue: e) }
        case ("cuenta", let e?): await cambiarAdmin(e == "admin")
        case ("openclaw", let e?): 
            openclaw = WireService(rawValue: e) ?? openclaw
            pasarela.poner(openclaw: openclaw)
            await broadcast()
        case ("casa", let e?): casa = e
        default: return false
        }
        return true
    }
}

func enviar(_ c: FramedConnection, _ r: WireResponse) async throws {
    let cuerpo = try WireCodec.encode(r)
    try await withDeadline(.seconds(2)) { try await c.send(cuerpo) }
}

/// Connection numbers (a take belongs to the connection that opened it).
actor Contador {
    private var n = 0
    func siguiente() -> Int { n += 1; return n }
}
let contador = Contador()

func serve(_ c: FramedConnection, _ agent: StandIn) async {
    let id = await contador.siguiente()
    defer { c.cancel(); Task { await agent.drop(c); await agent.soltar(id) } }
    do {
        try await c.start()
        var saludado = false
        var suscrita = false
        while true {
            let request = try WireCodec.decodeRequest(try await c.receive())
            // Like the real agent: `hello` first, or the connection is dropped.
            if case .hello = request { saludado = true } else if !saludado { return }
            let response: WireResponse
            var conversacion = false
            if case .gatewayCall(let g) = request {
                if g.op == .houseStream, await agent.puedePasar {
                    // Like the gateway: the whole house, its changes, and the end after 25 s.
                    // In parts: a frame holds 64 KiB and a big house does not fit.
                    let id = UUID()
                    defer { Task { await agent.cierraCasa(id) } }
                    var queda = Substring(await agent.aperturaCasa(id))
                    while !queda.isEmpty {
                        try await enviar(c, .gatewayPart(WireGatewayPart(status: 200, text: String(queda.prefix(6000)), last: false)))
                        queda = queda.dropFirst(6000)
                    }
                    for _ in 0..<25 {
                        try await Task.sleep(for: .seconds(1))
                        if let t = await agent.latidoCasa(id) { try await enviar(c, .gatewayPart(WireGatewayPart(status: 200, text: t, last: false))) }
                    }
                    try await enviar(c, .gatewayPart(WireGatewayPart(status: 200, text: "", last: true)))
                } else if g.op == .messageSend {
                    var todo = "", ultima = false
                    while !ultima {
                        try await enviar(c, .gatewayNext)
                        guard case .gatewayBody(let b) = try WireCodec.decodeRequest(try await c.receive()) else { return }
                        (todo, ultima) = (todo + b.text, b.last)
                    }
                    for p in await agent.pasar(WireGatewayCall(op: g.op, id: g.id, sub: nil, body: todo)) { try await enviar(c, p) }
                } else {
                    for p in await agent.pasar(g) { try await enviar(c, p) }
                }
                continue
            } else if case .watchSystemState(let w) = request {
                response = await agent.vigilar(w.on, conexion: id, c)
            } else if case .watchApprovals = request {
                response = await agent.vigilarPermisos(conexion: id, c)
            } else if case .watchActivity(let w) = request {
                response = await agent.vigilarActividad(w.on, conexion: id, c)
            } else if case .watchAlerts = request {
                response = await agent.vigilarAvisos(conexion: id, c)
            } else if case .answerApproval(let a) = request {
                response = await agent.contestarPermiso(a)
            } else if StandIn.esDeConversacion(request) {
                response = await agent.conversar(request, conexion: id, suscrita: suscrita)
                conversacion = true
            } else {
                response = await agent.answer(request)
            }
            if case .conversationSubscribed = response { await agent.callar(id) }
            // Every write has a deadline: a client that stops reading is dropped, like the core.
            try await enviar(c, response)
            // Like the core: the first read soon after the watch starts.
            if case .systemStateWatch(let w) = response, w.on { await agent.empujarCasa() }
            if case .approvalsSubscribed = response { try await enviar(c, await agent.vistaPermisos()) }
            if case .activityWatch(let w) = response, w.on { try await enviar(c, await agent.vistaActividad()) }
            if case .alertsSubscribed = response {
                for v in await agent.vistaAvisos() { try await enviar(c, v) }
            }
            if case .subscribe = request, case .subscribed = response {
                await agent.subscribe(c)
                try await enviar(c, WireResponse.event(await agent.status))
            }
            if case .conversationSubscribed = response {
                suscrita = true
                await agent.suscribirConversacion(id, c)
            } else if case .listSubscribed = response {
                try await enviar(c, await agent.catalogo())
                try await enviar(c, await agent.suscribirLista(id, c))
            } else if conversacion {
                // Like the core: the changed view follows the answer.
                await agent.difundir()
            }
        }
    } catch {
        // Client gone or sent garbage: drop it, like the real agent.
    }
}

let options = Options(CommandLine.arguments)
let agent = StandIn(options)

/// The stand-in's socket directory: created private (0700) or, if it exists, ours and a real
/// directory (never a symlink); never the real agent's directory, whatever path leads there.
func prepararSocket(_ socket: String) -> String {
    let dir = (socket as NSString).deletingLastPathComponent
    let uid = getuid()
    var d = stat()
    if lstat(dir, &d) != 0 {
        guard mkdir(dir, 0o700) == 0 else { fail("cannot create \(dir)") }
        guard lstat(dir, &d) == 0 else { fail("cannot read \(dir)") }
    }
    guard d.st_mode & S_IFMT == S_IFDIR, d.st_uid == uid else { fail("\(dir) is not a directory of ours (symlinks refused)") }
    guard chmod(dir, 0o700) == 0 else { fail("cannot make \(dir) private") }
    // Canonical path: no route through symlinks into the real agent's directory.
    guard let real = realpath(dir, nil) else { fail("cannot resolve \(dir)") }
    let canonico = String(cString: real)
    free(real)
    let realAgente = ((AgentSocket.defaultPath as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
    if canonico.contains("/com.fogar.agent/") || canonico.hasSuffix("/com.fogar.agent") || canonico.hasPrefix(realAgente) {
        fail("refusing a path under the real agent's directory (\(canonico)); use another --socket")
    }
    let ruta = canonico + "/" + (socket as NSString).lastPathComponent
    // Remove a previous stand-in's socket only: a socket file of ours, nothing else.
    var s = stat()
    if lstat(ruta, &s) == 0 {
        guard s.st_mode & S_IFMT == S_IFSOCK, s.st_uid == uid else { fail("\(ruta) exists and is not our socket") }
        unlink(ruta)
    }
    return ruta
}

let rutaSocket = prepararSocket(options.socket)

let parameters = NWParameters.tcp
parameters.requiredLocalEndpoint = .unix(path: rutaSocket)
guard let listener = try? NWListener(using: parameters) else { fail("cannot listen on \(rutaSocket)") }
listener.newConnectionHandler = { connection in
    Task { await serve(FramedConnection(accepted: connection), agent) }
}
listener.stateUpdateHandler = { state in
    switch state {
    case .ready: print("fogar-standin: listening on \(rutaSocket) (phase \(options.phase), ipc v\(options.version))")
    case .failed(let e): fail("listener failed: \(e)")
    default: break
    }
}
listener.start(queue: .main)
// Ctrl-C: the socket file is left behind; the next start unlinks it before listening.
signal(SIGINT, SIG_DFL)

Task.detached {
    while let line = readLine() {
        let word = line.trimmingCharacters(in: .whitespaces)
        if word == "quit" { unlink(rutaSocket); exit(0) }
        if word.isEmpty { continue }
        if await agent.orden(word.split(separator: " ").map(String.init)) { print("conversación -> \(word)"); continue }
        await agent.set(link: word); print("phase -> \(word)")
    }
}
dispatchMain()
