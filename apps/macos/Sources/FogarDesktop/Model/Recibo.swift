import FogarWire

/// How a permission ended, kept by the app for its chat's thread: the agent holds a closed one for
/// seconds and the history brings none. Memory only, and never the command.
struct Recibo: Equatable {
    /// Without `summary` (the command, or what a plugin says it will do).
    private(set) var permiso: WireApproval
    /// The turn it closed in, live and (once known) in the history; both `nil`: not known.
    private(set) var turno: String?
    private(set) var historia: String?

    /// By conversation.
    static let tope = 20

    init?(_ a: WireApproval) {
        guard a.resolved != nil else { return nil }
        permiso = WireApproval(id: a.id, conversation: a.conversation, kind: a.kind, title: a.title, summary: "",
                               risk: a.risk, expires_at: nil, resolved: a.resolved, cut: false)
    }

    /// The closed ones of a push join the kept ones, each in the last turn of its chat if that is the
    /// one on screen (`vista`): entries carry no time, so later nobody could tell. Over `tope` in a conversation, its oldest goes.
    static func sumar(_ items: [WireApproval], a recibos: [Recibo], vista: WireConversation? = nil) -> [Recibo] {
        var r = recibos
        for var nuevo in items.compactMap(Recibo.init) {
            if let i = r.firstIndex(where: { $0.permiso.id == nuevo.permiso.id }) {
                r[i].permiso = nuevo.permiso
            } else {
                if let vista, let t = nuevo.turnos(de: vista)?.last {
                    nuevo.turno = t.turn_id.isEmpty ? nil : t.turn_id
                    nuevo.historia = t.history_id
                }
                r.append(nuevo)
                let suyos = r.indices.filter { r[$0].permiso.conversation == nuevo.permiso.conversation }
                if suyos.count > tope { r.remove(at: suyos[0]) }
            }
        }
        return r
    }

    /// The history's id joins its turn later (a chat read again has no live ids).
    mutating func situar(en v: WireConversation) {
        guard let turno, historia == nil, let t = turnos(de: v)?.last(where: { $0.turn_id == turno }) else { return }
        historia = t.history_id
    }

    private func turnos(de v: WireConversation) -> [WireTurn]? {
        guard v.state == .ready, v.id == permiso.conversation else { return nil }
        return v.entries.compactMap { if case .turn(let t) = $0 { t } else { nil } }
    }

    /// The receipts by the entry they follow; `entradas.count`: at the end, their place not known.
    /// One whose turn is in history not loaded yet is left out until its page is.
    static func repartir(_ recibos: [Recibo], en entradas: [WireEntry]) -> [Int: [WireApproval]] {
        var r: [Int: [WireApproval]] = [:]
        for x in recibos {
            let i = entradas.lastIndex {
                guard case .turn(let t) = $0 else { return false }
                return (x.turno != nil && t.turn_id == x.turno) || (x.historia != nil && t.history_id == x.historia)
            }
            if let i = i ?? (x.historia == nil ? entradas.count : nil) { r[i, default: []].append(x.permiso) }
        }
        return r
    }
}
