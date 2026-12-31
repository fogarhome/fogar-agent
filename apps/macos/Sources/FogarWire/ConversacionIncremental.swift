import Foundation

/// The conversation as one connection's frames build it (IPC v23): a whole `conversation` is the
/// new base (numbered 0) and each `conversation_patch` applies to the one before, exactly like
/// `fogar-host::ipc_wire::apply_conversation_patch`, all or nothing. A patch that does not apply
/// exactly (wrong `seq`, a range or `count` that does not match, `append` on a message, a `head`
/// with entries, or entries left out when it was read) leaves the view untouched and is refused;
/// so is every patch after it until the next whole view. The reader then keeps what it shows and
/// asks for the whole view again (`subscribe_conversation`): never a wrongly joined text.
public struct ConversacionIncremental: Sendable, Equatable {
    /// The view after the last frame applied; `nil` before the first whole one and after
    /// `conversation_subscribed`. Kept as it was when a patch is refused.
    public private(set) var vista: WireConversation?
    /// The number of the frame `vista` comes from (a whole view is 0).
    public private(set) var seq: UInt32 = 0
    /// Whether the next patch may apply: there is a view, read exactly, and no patch failed since.
    public private(set) var aplicable = false

    public init() {}

    /// Starts from `vista`, the view after the frame numbered `seq`.
    public init(vista: WireConversation, seq: UInt32) {
        self.vista = vista
        self.seq = seq
        aplicable = true
    }

    /// A whole `conversation`: the new base, numbered 0. `exacta` is false when it was read with
    /// entries left out (`WireCodec.decodeResponseToleranteExacta`): its indices no longer match
    /// the agent's, so no patch applies to it.
    public mutating func entera(_ v: WireConversation, exacta: Bool = true) {
        vista = v
        seq = 0
        aplicable = exacta
    }

    /// `conversation_subscribed`: the next view goes whole; no patch applies until it comes.
    public mutating func suscrita() {
        vista = nil
        seq = 0
        aplicable = false
    }

    /// Applies `p` and returns the rebuilt view, or `nil` when it does not apply exactly: then
    /// `vista` and `seq` are untouched and every patch is refused until a whole view comes.
    /// `exacta` is false when `p` was read with entries left out.
    public mutating func aplicar(_ p: WireConversationPatch, exacta: Bool = true) -> WireConversation? {
        guard aplicable, exacta, let v = vista, let nueva = Self.aplicado(p, a: v, seq: seq) else {
            aplicable = false
            return nil
        }
        vista = nueva
        seq = p.seq
        return nueva
    }

    /// `p` applied to `v`, the view after the frame numbered `seq`; `nil` when it does not apply.
    /// The common case (more reply text, a new step) copies the entries once, as copy-on-write
    /// would anyway while the previous view is still shown, and rebuilds only the last turn.
    static func aplicado(_ p: WireConversationPatch, a v: WireConversation, seq: UInt32) -> WireConversation? {
        // A UInt32 always fits an Int on the 64-bit Macs this app runs on.
        let drop = Int(p.drop)
        let keep = Int(p.keep)
        let (fin, desborda) = drop.addingReportingOverflow(keep)
        guard !desborda, fin <= v.entries.count else { return nil }
        if p.append != nil {
            guard keep > 0, case .turn = v.entries[fin - 1] else { return nil }
        }
        guard p.seq == seq &+ 1,
              keep + p.tail.count == Int(p.count),
              p.head?.entries.isEmpty ?? true
        else { return nil }

        var entradas: [WireEntry]
        if drop == 0, fin == v.entries.count {
            entradas = v.entries
        } else {
            entradas = Array(v.entries[drop..<fin])
        }
        entradas.reserveCapacity(Int(p.count))
        if let a = p.append, case .turn(let t)? = entradas.last {
            entradas[entradas.count - 1] = .turn(WireTurn(
                turn_id: t.turn_id, source: t.source, by_name: t.by_name, by_self: t.by_self,
                reply: t.reply + a, progress: t.progress, tool: t.tool, outcome: t.outcome,
                error_code: t.error_code, history_id: t.history_id, steps: t.steps,
                files: t.files, files_left_out: t.files_left_out))
        }
        entradas.append(contentsOf: p.tail)
        // `head` replaces every field but the entries.
        let h = p.head ?? v
        return WireConversation(
            id: h.id, activity: h.activity, live: h.live, draft: h.draft, entries: entradas,
            state: h.state, mic: h.mic, transcriber: h.transcriber, notice: h.notice,
            read_only: h.read_only, agents: h.agents, default_agent: h.default_agent,
            notify_device: h.notify_device, has_older: h.has_older, older_from: h.older_from,
            listen: h.listen, learned: h.learned)
    }
}
