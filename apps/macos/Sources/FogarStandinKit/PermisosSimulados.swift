import FogarWire
import Foundation

/// The stand-in agent's approvals tray (IPC v10): synthetic examples of every case the app has to
/// draw (normal, high risk, a command cut by the agent, one already closed in OpenClaw) and the
/// gateway's answer rules (§20): only pending ids, high risk only for an administrator. Pure, so
/// it can be tested; the data is synthetic.
public struct PermisosSimulados: Sendable {
    public private(set) var items: [WireApproval]
    public var admin: Bool

    /// `ahora`: the stand-in's start (the first request expires 90 s later, so the countdown
    /// moves). `muchos`: the core's cap (64 pending) with a command several KB long, for break-ui.
    public init(admin: Bool, ahora: Date, muchos: Bool = false) {
        self.admin = admin
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let pronto = f.string(from: ahora.addingTimeInterval(90))
        let luego = ISO8601DateFormatter().string(from: ahora.addingTimeInterval(1800))
        items = Self.ejemplos(pronto: pronto, luego: luego)
        guard muchos else { return }
        let largo = String(repeating: "rsync -az --delete ~/Documentos/ backup@nas:/volume1/copias/ && ", count: 30)
        items.append(WireApproval(id: "sim-largo", conversation: "c-1", kind: .exec, title: "Ejecutar un comando",
                                  summary: largo, risk: .normal, expires_at: luego,
                                  resolved: nil, cut: false))
        for n in items.count..<64 {
            items.append(WireApproval(id: "sim-\(n)", conversation: n.isMultiple(of: 2) ? "c-1" : "c-2", kind: .plugin,
                                      title: "Crear el recordatorio número \(n) de una lista bastante larga de la compra",
                                      summary: "Comprar pan, leche y huevos", risk: n.isMultiple(of: 5) ? .high : .normal,
                                      expires_at: luego, resolved: nil, cut: false))
        }
    }

    public var vista: WireApprovals { WireApprovals(items: items, can_approve_high: admin) }

    /// `answer_approval`, as the core answers after the gateway: `done` closes it in the tray.
    public mutating func contestar(_ id: String, aprobar: Bool) -> WireApprovalOutcome {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return .gone }
        let a = items[i]
        guard a.resolved == nil else { return .gone }
        if aprobar, a.risk == .high, !admin { return .forbidden }
        items[i] = Self.cerrada(a, aprobar ? .approved : .denied, por: "Sito")
        return .done
    }

    static func cerrada(_ a: WireApproval, _ d: WireApprovalDecision, por: String?) -> WireApproval {
        WireApproval(id: a.id, conversation: a.conversation, kind: a.kind, title: a.title, summary: a.summary,
                     risk: a.risk, expires_at: a.expires_at,
                     resolved: WireApprovalResolution(decision: d, by: por), cut: a.cut)
    }

    static func ejemplos(pronto: String, luego: String) -> [WireApproval] { [
        WireApproval(id: "sim-plugin", conversation: "c-1", kind: .plugin,
                     title: "Enviar un correo a Ana",
                     summary: "Asunto: Cena del viernes\nTe confirmo la reserva a las 21:00.",
                     risk: .normal, expires_at: pronto, resolved: nil, cut: false),
        WireApproval(id: "sim-exec", conversation: "c-1", kind: .exec,
                     title: "Ejecutar un comando",
                     summary: "du -sh ~/Library/Caches/* | sort -h | tail -5",
                     risk: .high, expires_at: luego, resolved: nil, cut: false),
        WireApproval(id: "sim-cut", conversation: "c-2", kind: .exec,
                     title: "Ejecutar un comando largo",
                     summary: "find / -name '*.log' -mtime +30 -exec rm {} \\; && echo <U+202E>hecho",
                     risk: .high, expires_at: nil, resolved: nil, cut: true),
        WireApproval(id: "sim-hecha", conversation: "c-1", kind: .plugin,
                     title: "Encender la luz del salón", summary: "light.salon → on", risk: .normal,
                     expires_at: nil, resolved: WireApprovalResolution(decision: .approved, by: "OpenClaw"),
                     cut: false),
        WireApproval(id: "sim-caducada", conversation: "c-2", kind: .plugin,
                     title: "Abrir la puerta del garaje", summary: "cover.garaje → open", risk: .high,
                     expires_at: nil, resolved: WireApprovalResolution(decision: .expired, by: nil), cut: false),
    ] }
}
