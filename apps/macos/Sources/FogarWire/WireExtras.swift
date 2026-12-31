import Foundation

// Hand-written companions to the generated Wire.swift (never edit that file by hand).

/// IPC protocol version this app speaks (`fogar_ports::ipc::IPC_VERSION`). 2 = S1, 3 = reconnect,
/// 4 = conversation (S2), 5 = account (login/logout; pair/unpair removed), 6 = the conversations
/// over `/events` (list, open, new; messages and turns as entries; no `turn_visible`), 7 = writing
/// for real (send now, withdraw, the agent of a new conversation, older pages, notification device), 8 = listening to a reply on demand,
/// 9 = the account and OpenClaw in the status, the home's state for administrators,
/// 10 = the approvals (watch them, answer one), 11 = dictation from any app (the take's mode and
/// destination, `set_capture_mode`, `deliver`, the voice level and `dictated` pushes),
/// 12 = the person's speech vocabulary (list/add/delete) and what the gateway learned of it
/// (`WireConversation.learned`); 13 = the turn steps (`WireTurn.steps`, `step_io`),
/// 14 = the core of 11: `capture_level` is pushed during every take, `dictated` ends a system one;
/// 15 = the conversation groups (`WireSummary.group`, `conversation_groups`, `create_group`,
/// `move_to_group`, `rename_group`, `delete_group`); 16 = whether the list came
/// (`WireConversations.state`); 17 = a GitHub link's state (`ask_github_state`, `github_state`);
/// 18 = whether the open conversation's history came (`WireConversation.state`);
/// 19 = why a take's text is incomplete (`WireNotice.incomplete`, `WireDictated.incomplete`);
/// 20 = timers, reminders and their alerts (`watch_alerts`, `alert_shown`, `listen_alert`,
/// `alert_seen`, `snooze_alert`, `cancel_automation`, `alerts`, `automations`, `alert_done`);
/// 22 = the alerts of scheduled orders (`order`, `WireAlert.outcome` and `sticky`, `continue_order`,
/// `not_waiting`); 23 = the conversation goes whole only when it must and otherwise as
/// `conversation_patch` (`ConversacionIncremental` rebuilds it); 24 = the gateway's settings and
/// house (`gateway_call`, `gateway_part`, `gateway_failed`) and what the account may do
/// (`WireAccount.permissions`); 25 = 23 and 24 together. 21 is taken by another change.
/// 26 = changing one's own password (`my_password`) and choosing it when signing in with a temporary
/// one (`WireLogin.new_password`, three `login_failed` reasons), and archiving a conversation
/// (`archived_conversations`, `conversation_archive`, `conversation_unarchive`), and deleting one
/// (`conversation_delete`, `WireSummary.deleting`). 27 = files in a conversation (`message_send` with
/// its body in `gateway_body` parts, each after a `gateway_next`, `conversation_create`, `message_file`,
/// `WireMessage.attachments`). 28 = the files of a reply (`WireTurn.files` and `files_left_out`).
public let ipcVersion: UInt32 = 28

public enum WireCodec {
    public static func encode(_ value: some Encodable) throws -> Data {
        try JSONEncoder().encode(value)
    }

    public static func decodeResponse(_ body: Data) throws -> WireResponse {
        try JSONDecoder().decode(WireResponse.self, from: body)
    }

    public static func decodeRequest(_ body: Data) throws -> WireRequest {
        try JSONDecoder().decode(WireRequest.self, from: body)
    }
}

/// `print` and interpolation of a login (or a `WireRequest` holding one) never show the password.
/// `dump` and `Mirror` still do: never use them on a request.
extension WireLogin: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { "WireLogin(address: \(address), username: \(username), password: <redacted>)" }
    public var debugDescription: String { description }
}

/// Passwords go up in a call, and device keys and pairing codes come down in its answer.
extension WireGatewayCall: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { "WireGatewayCall(\(op), \(body?.utf8.count ?? 0) B)" }
    public var debugDescription: String { description }
}

extension WireGatewayBody: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { "WireGatewayBody(\(text.utf8.count) B, last: \(last))" }
    public var debugDescription: String { description }
}

/// A file's name is a person's words.
extension WireAttachment: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { "WireAttachment(\(index), \(size) B)" }
    public var debugDescription: String { description }
}

extension WireReplyFile: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        "WireReplyFile(\(message_id ?? "-")/\(index.map(String.init) ?? "-"), \(size) B, \(error ?? "ok"))"
    }
    public var debugDescription: String { description }
}

extension WireTurn {
    /// A turn without files. Never to copy one: `files` and `files_left_out` would be lost.
    public init(
        turn_id: String, source: WireSource, by_name: String?, by_self: Bool, reply: String,
        progress: WireProgress?, tool: String?, outcome: WireOutcome?, error_code: String?,
        history_id: String?, steps: [WireStep]
    ) {
        self.init(
            turn_id: turn_id, source: source, by_name: by_name, by_self: by_self, reply: reply,
            progress: progress, tool: tool, outcome: outcome, error_code: error_code,
            history_id: history_id, steps: steps, files: [], files_left_out: 0)
    }
}

extension WireGatewayPart: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { "WireGatewayPart(\(status), \(text.utf8.count) B, last: \(last))" }
    public var debugDescription: String { description }
}

/// The dictated words are the person's: never in a log, `print` or `dump`.
extension WireDictated: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { "WireDictated(\(text.utf8.count) B, partial: \(partial))" }
    public var debugDescription: String { description }
}

/// The person's words, like `WireDictated`.
extension WireAlert: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { "WireAlert(\(id), \(kind), ring: \(ring), text: \(text?.utf8.count ?? 0) B)" }
    public var debugDescription: String { description }
}

extension WireAutomation: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { "WireAutomation(\(id), \(kind), text: \(text?.utf8.count ?? 0) B)" }
    public var debugDescription: String { description }
}

// MARK: Tolerant reading of the conversation (an agent newer than this app)

extension WireCodec {
    /// Like `decodeResponse`, but a value this app does not know inside a conversation frame never
    /// costs the connection: an unknown enum value in the view reads as its closest known meaning
    /// (an unknown activity as `awaiting_reply`, an unknown outcome as `error`, an unknown progress
    /// as `working`, an unknown source as `push`, an unknown message state as `delivered`), an
    /// entry of an unknown kind is left out, and an undecodable answer to a request reads as
    /// `refused`, so the answers' order is kept. A `conversation_patch` (v23) is read the same way.
    /// A frame of an unknown type still throws.
    public static func decodeResponseTolerante(_ body: Data) throws -> WireResponse {
        try decodeResponseToleranteExacta(body).respuesta
    }

    /// Like `decodeResponseTolerante`, and says whether a conversation or a patch was read exactly:
    /// `exacta` is false when an entry of a kind this app does not know was left out. Its indices
    /// then no longer match the agent's, so no patch can be applied to (or as) it exactly
    /// (`ConversacionIncremental` refuses it and the app asks for the whole view again).
    public static func decodeResponseToleranteExacta(_ body: Data) throws -> (respuesta: WireResponse, exacta: Bool) {
        do {
            let estricta = try decodeResponse(body)
            return (estricta, true)
        } catch let e as DecodingError {
            struct Tipo: Decodable { let type: String }
            guard let t = try? JSONDecoder().decode(Tipo.self, from: body) else { throw e }
            switch t.type {
            case "conversation":
                struct SobreVista: Decodable { let data: ConversacionTolerante }
                let c = try JSONDecoder().decode(SobreVista.self, from: body).data
                return (.conversation(c.wire), c.exacta)
            case "conversation_patch":
                struct SobreParche: Decodable { let data: ParcheTolerante }
                let p = try JSONDecoder().decode(SobreParche.self, from: body).data
                return (.conversationPatch(p.wire), p.exacto)
            case "capture_refused", "text_refused", "mic_permission":
                return (.refused(WireRefused(reason: "unintelligible answer")), true)
            default:
                throw e
            }
        }
    }
}

struct TurnoTolerante: Decodable {
    let wire: WireTurn

    enum K: String, CodingKey {
        case turn_id, source, by_name, by_self, reply, progress, tool, outcome, error_code, history_id, steps
        case files, files_left_out
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        let progreso = try c.decodeIfPresent(String.self, forKey: .progress)
        let desenlace = try c.decodeIfPresent(String.self, forKey: .outcome)
        let fuente = try c.decode(String.self, forKey: .source)
        wire = WireTurn(
            turn_id: try c.decode(String.self, forKey: .turn_id),
            source: WireSource(rawValue: fuente) ?? WireSource.push,
            by_name: try c.decodeIfPresent(String.self, forKey: .by_name),
            by_self: try c.decode(Bool.self, forKey: .by_self),
            reply: try c.decode(String.self, forKey: .reply),
            progress: progreso.map { WireProgress(rawValue: $0) ?? WireProgress.working },
            tool: try c.decodeIfPresent(String.self, forKey: .tool),
            outcome: desenlace.map { WireOutcome(rawValue: $0) ?? WireOutcome.error },
            error_code: try c.decodeIfPresent(String.self, forKey: .error_code),
            history_id: try c.decodeIfPresent(String.self, forKey: .history_id),
            // v13: steps it cannot read never cost the turn's text.
            steps: (try? c.decodeIfPresent([WireStep].self, forKey: .steps)) ?? [],
            // v28: nor do its files.
            files: (try? c.decodeIfPresent([WireReplyFile].self, forKey: .files)) ?? [],
            files_left_out: (try? c.decodeIfPresent(UInt32.self, forKey: .files_left_out)) ?? 0)
    }
}

struct MensajeTolerante: Decodable {
    let wire: WireMessage

    enum K: String, CodingKey {
        case id, text, mine, from_name, state, error_code, history_id, attachments
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        let estado = try c.decode(String.self, forKey: .state)
        wire = WireMessage(
            id: try c.decode(String.self, forKey: .id),
            text: try c.decode(String.self, forKey: .text),
            mine: try c.decode(Bool.self, forKey: .mine),
            from_name: try c.decodeIfPresent(String.self, forKey: .from_name),
            state: WireMessageState(rawValue: estado) ?? WireMessageState.delivered,
            error_code: try c.decodeIfPresent(String.self, forKey: .error_code),
            history_id: try c.decodeIfPresent(String.self, forKey: .history_id),
            // v27: files it cannot read never cost the message's text.
            attachments: (try? c.decodeIfPresent([WireAttachment].self, forKey: .attachments)) ?? [])
    }
}

/// One entry; `wire` is nil for a kind this app does not know (left out of the view).
struct EntradaTolerante: Decodable {
    let wire: WireEntry?

    enum K: String, CodingKey { case type, data }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        switch try c.decode(String.self, forKey: .type) {
        case "message": wire = .message(try c.decode(MensajeTolerante.self, forKey: .data).wire)
        case "turn": wire = .turn(try c.decode(TurnoTolerante.self, forKey: .data).wire)
        default: wire = nil
        }
    }
}

struct ConversacionTolerante: Decodable {
    let wire: WireConversation
    /// No entry was left out.
    let exacta: Bool

    enum K: String, CodingKey {
        case id, activity, live, draft, entries, mic, transcriber, notice, read_only
        case agents, default_agent, notify_device, has_older, older_from, listen, learned, state
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        let actividad = try c.decode(String.self, forKey: .activity)
        let mic = try c.decode(String.self, forKey: .mic)
        let transcriptor = try c.decode(String.self, forKey: .transcriber)
        let entradas = try c.decode([EntradaTolerante].self, forKey: .entries)
        let conocidas = entradas.compactMap(\.wire)
        exacta = conocidas.count == entradas.count
        wire = WireConversation(
            id: try c.decodeIfPresent(String.self, forKey: .id),
            // An unknown activity is «Fogar is busy» (neutral), never `idle`: an `idle` guess could
            // hide a take that is still open.
            activity: WireActivity(rawValue: actividad) ?? WireActivity.awaitingReply,
            live: try c.decode(String.self, forKey: .live),
            draft: try c.decodeIfPresent(String.self, forKey: .draft),
            entries: conocidas,
            // v18: absent, or a state this app does not know, reads as before it: what is there.
            state: (try? c.decodeIfPresent(WireListState.self, forKey: .state)) ?? .ready,
            mic: WireMic(rawValue: mic) ?? WireMic.unknown,
            transcriber: WireService(rawValue: transcriptor) ?? WireService.unknown,
            // A notice this app does not know reads as none.
            notice: (try? c.decodeIfPresent(WireNotice.self, forKey: .notice)) ?? nil,
            read_only: try c.decode(Bool.self, forKey: .read_only),
            // v7: absent reads as unknown (no agents, notification device unknown, nothing older).
            agents: try c.decodeIfPresent([String].self, forKey: .agents) ?? [],
            default_agent: try c.decodeIfPresent(String.self, forKey: .default_agent),
            notify_device: try c.decodeIfPresent(Bool.self, forKey: .notify_device),
            has_older: try c.decodeIfPresent(Bool.self, forKey: .has_older) ?? false,
            older_from: try c.decodeIfPresent(String.self, forKey: .older_from),
            // v8: absent, or a state this app does not know, reads as nothing being listened to.
            listen: (try? c.decodeIfPresent(WireListenView.self, forKey: .listen)) ?? nil,
            // v10: absent, or entries this app does not know, reads as nothing learned.
            learned: (try? c.decodeIfPresent(WireLearned.self, forKey: .learned)) ?? nil)

    }
}

/// A `conversation_patch` (v23) read like the whole view: `head` as a tolerant view, `tail` with
/// the entries of unknown kinds left out (`exacto` is false then: it cannot be applied exactly).
struct ParcheTolerante: Decodable {
    let wire: WireConversationPatch
    let exacto: Bool

    enum K: String, CodingKey { case seq, head, drop, keep, append, tail, count }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: K.self)
        let cabeza = try c.decodeIfPresent(ConversacionTolerante.self, forKey: .head)
        let cola = try c.decode([EntradaTolerante].self, forKey: .tail)
        let conocidas = cola.compactMap(\.wire)
        exacto = conocidas.count == cola.count && (cabeza?.exacta ?? true)
        wire = WireConversationPatch(
            seq: try c.decode(UInt32.self, forKey: .seq),
            head: cabeza?.wire,
            drop: try c.decode(UInt32.self, forKey: .drop),
            keep: try c.decode(UInt32.self, forKey: .keep),
            append: try c.decodeIfPresent(String.self, forKey: .append),
            tail: conocidas,
            count: try c.decode(UInt32.self, forKey: .count))
    }
}
