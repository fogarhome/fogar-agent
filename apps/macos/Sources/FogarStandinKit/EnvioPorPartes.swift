import FogarWire

/// The view frames of one connection, like the core's (IPC v23): the first is the whole view, and
/// each one after it only what changed since the last one sent.
public struct EnvioPorPartes: Sendable {
    private var enviada: WireConversation?
    private var seq: UInt32 = 0

    public init() {}

    /// The frame that takes the reader from the last one to `v`; `nil` when nothing changed.
    public mutating func trama(_ v: WireConversation) -> WireResponse? {
        guard let antes = enviada, antes.id == v.id, antes.state == v.state else { return entera(v) }
        guard antes != v else { return nil }
        // The oldest ones the bounded view let go.
        let quitadas = v.entries.first.flatMap { antes.entries.firstIndex(of: $0) } ?? 0
        let quedan = Array(antes.entries.dropFirst(quitadas))
        var iguales = zip(quedan, v.entries).prefix { $0 == $1 }.count
        var anadido: String?
        if iguales < quedan.count, iguales < v.entries.count,
           case .turn(let a) = quedan[iguales], case .turn(let d) = v.entries[iguales],
           d.reply.utf8.starts(with: a.reply.utf8), a.con(reply: d.reply) == d {
            anadido = String(decoding: d.reply.utf8.dropFirst(a.reply.utf8.count), as: UTF8.self)
            iguales += 1
        }
        guard iguales > 0 else { return entera(v) } // nothing in common
        let cabeza = v.sinEntradas
        enviada = v
        seq += 1
        return .conversationPatch(WireConversationPatch(
            seq: seq, head: antes.sinEntradas == cabeza ? nil : cabeza, drop: UInt32(quitadas), keep: UInt32(iguales),
            append: anadido, tail: Array(v.entries[iguales...]), count: UInt32(v.entries.count)))
    }

    private mutating func entera(_ v: WireConversation) -> WireResponse {
        enviada = v
        seq = 0
        return .conversation(v)
    }
}

private extension WireConversation {
    var sinEntradas: WireConversation {
        WireConversation(id: id, activity: activity, live: live, draft: draft, entries: [], state: state, mic: mic,
                         transcriber: transcriber, notice: notice, read_only: read_only, agents: agents,
                         default_agent: default_agent, notify_device: notify_device, has_older: has_older,
                         older_from: older_from, listen: listen, learned: learned)
    }
}

private extension WireTurn {
    func con(reply: String) -> WireTurn {
        WireTurn(turn_id: turn_id, source: source, by_name: by_name, by_self: by_self, reply: reply, progress: progress,
                 tool: tool, outcome: outcome, error_code: error_code, history_id: history_id, steps: steps,
                 files: files, files_left_out: files_left_out)
    }
}
