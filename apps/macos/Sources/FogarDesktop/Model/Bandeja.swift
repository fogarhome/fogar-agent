import FogarWire
import Foundation
import LocalAuthentication
import Observation

/// What a card lets the person do with a request (`Bandeja.permite`).
enum Permite: Equatable {
    /// Denegar and Aprobar.
    case contestar
    /// High risk and this account is not an administrator: only Denegar.
    case soloAdmin
    /// A command the agent had to cut or the gateway sent cut, or one with invisible or bidi
    /// characters (`ocultos`): what would run is not what reads on screen, so it is approved
    /// where it is shown whole (OpenClaw's Control UI). Denegar stays.
    case verEntero
    /// Closed (approved, denied, expired or answered elsewhere): nothing left to do.
    case cerrada
}

/// The approvals tray (IPC v10): the requests the agent pushes on the conversation connection,
/// and the answers, each on a side connection (the core waits on the gateway for it). One tray
/// for the menu bar, the window's popover and the open conversation.
@Observable
final class Bandeja {
    @ObservationIgnored let link: ConversationLink
    /// Answers on their way (both buttons of that card wait).
    private(set) var ocupadas: Set<String> = []
    /// The last answer that did not go through, by request (dropped with the request).
    private(set) var avisos: [String: String] = [:]
    /// The window's popover (the top band's pill, ⌘⇧P).
    var mostrar = false
    /// Requests already announced to VoiceOver, kept across reconnects so a resubscription does
    /// not announce the whole tray again.
    @ObservationIgnored private var anunciadas: Set<String> = []

    init(link: ConversationLink) {
        self.link = link
    }

    /// Oldest first; empty while not subscribed.
    var items: [WireApproval] { link.permisos?.items ?? [] }
    var pendientes: [WireApproval] { items.filter { $0.resolved == nil } }

    /// The open conversation's requests (shown over its box).
    func de(conversacion id: String?) -> [WireApproval] {
        guard let id else { return [] }
        return items.filter { $0.conversation == id }
    }

    func permite(_ a: WireApproval) -> Permite {
        Self.permite(a, puedeAlto: link.permisos?.can_approve_high)
    }

    static func permite(_ a: WireApproval, puedeAlto: Bool?) -> Permite {
        if a.resolved != nil { return .cerrada }
        if a.kind == .exec && (a.cut || a.summary.hasSuffix("…") || tieneOcultos(a.summary)) { return .verEntero }
        // `nil` (not known yet): the gateway decides and a refusal says so.
        if a.risk == .high && puedeAlto == false { return .soloAdmin }
        return .contestar
    }

    /// Characters that change how a text reads without showing themselves: controls (but line
    /// breaks and tabs), bidi overrides and isolates, zero-width marks, soft hyphen, BOM. A
    /// command with one does not run what it seems to say (U+202E turns «hecho» into «ohceh»).
    nonisolated static func esOculto(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x0A, 0x09: false
        case 0x00...0x1F, 0x7F...0x9F, 0xAD, 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2064,
             0x2066...0x2069, 0xFEFF: true
        default: false
        }
    }

    nonisolated static func tieneOcultos(_ s: String) -> Bool { s.unicodeScalars.contains(where: esOculto) }

    /// A summary long enough to be folded to its first lines (the card offers «Ver entero»).
    /// shortcut: counts characters and line breaks, not laid-out lines; measure if it misjudges.
    nonisolated static func plegable(_ s: String) -> Bool {
        s.count > 320 || s.reduce(0) { $1 == "\n" ? $0 + 1 : $0 } >= 6
    }

    /// Pending first, oldest first; the closed ones after them, in the order they came.
    nonisolated static func ordenar(_ x: [WireApproval]) -> [WireApproval] {
        x.filter { $0.resolved == nil } + x.filter { $0.resolved != nil }
    }

    /// The requests not announced yet (and forgets the ones that left the tray).
    func porAnunciar() -> [WireApproval] {
        guard link.permisos != nil else { return [] }
        let nuevas = pendientes.filter { !anunciadas.contains($0.id) }
        anunciadas = Set(items.map(\.id))
        return nuevas
    }

    /// Approve (after Touch ID or the Mac's password) or deny. A cancelled prompt does nothing.
    func contestar(_ a: WireApproval, aprobar: Bool) async {
        let p = permite(a)
        guard !ocupadas.contains(a.id), p != .cerrada, !aprobar || p == .contestar else { return }
        if aprobar, !(await Self.confirmar(a.title)) { return }
        ocupadas.insert(a.id)
        defer { ocupadas.remove(a.id) }
        let ids = Set(items.map(\.id))
        avisos = avisos.filter { ids.contains($0.key) }
        avisos[a.id] = nil
        let r = try? await link.pedirAparte(.answerApproval(WireAnswerApproval(id: a.id, approve: aprobar)),
                                            plazo: Conversacion.plazoAccion)
        switch r {
        case .approvalAnswered(let x)?: avisos[a.id] = Self.texto(x.outcome)
        case .refused?: avisos[a.id] = "Solo la app de Fogar firmada puede contestar."
        default: avisos[a.id] = "El agente no contestó. Prueba otra vez."
        }
    }

    /// What an answer that did not go through says (`done`: nothing, the push shows it closed).
    static func texto(_ o: WireApprovalOutcome) -> String? {
        switch o {
        case .done: nil
        case .alreadyResolved: "Ya lo contestaron desde otro sitio."
        case .gone: "Ya no está pendiente."
        case .forbidden: "Solo un admin puede aprobarlo."
        case .retry: "El gateway está ocupado. Prueba otra vez."
        case .notReady: "Sin conexión con el gateway. Prueba cuando vuelva."
        }
    }

    /// How a closed request ended.
    static func cierre(_ r: WireApprovalResolution) -> String {
        switch r.decision {
        case .approved: r.by.map { "Aprobado por \($0)" } ?? "Aprobado"
        case .denied: r.by.map { "Denegado por \($0)" } ?? "Denegado"
        case .expired: "Caducó sin respuesta"
        case .resolved: r.by.map { "Contestado por \($0)" } ?? "Contestado en otro sitio"
        }
    }

    /// The gateway's `expires_at` (ISO 8601, with or without fractional seconds); `nil` when it
    /// does not parse: then no countdown.
    static func caduca(_ s: String?) -> Date? {
        guard let s else { return nil }
        return conFraccion.date(from: s) ?? sinFraccion.date(from: s)
    }

    /// Kept: making one costs far more than reading a date, and every row and card asks for its own.
    private static let conFraccion: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let sinFraccion = ISO8601DateFormatter() // `.withInternetDateTime` is its default

    /// «Caduca en 1:05» under ten minutes, «Caduca en 25 min» above; «Caducando…» at zero.
    nonisolated static func cuentaAtras(_ fin: Date, ahora: Date) -> String {
        let s = Int(fin.timeIntervalSince(ahora).rounded(.up))
        if s <= 0 { return "Caducando…" }
        if s < 600 { return String(format: "Caduca en %d:%02d", s / 60, s % 60) }
        return "Caduca en \((s + 59) / 60) min"
    }

    /// Local friction before an approval (Touch ID, or the Mac's password): not a security
    /// boundary, the gateway decides. A Mac that cannot ask goes ahead.
    private static func confirmar(_ titulo: String) async -> Bool {
        let ctx = LAContext()
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return true }
        let que = titulo.count > 60 ? String(titulo.prefix(60)) + "…" : titulo
        return (try? await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "aprobar «\(que)»")) ?? false
    }
}
