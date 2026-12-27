import FogarWire
import Foundation

/// What Actividad follows: a conversation where Fogar is working or stopped at a permission. One
/// per conversation, only from what the agent pushes (the list, the approvals tray and, with Actividad
/// in sight, the running turns).
struct Trabajo: Identifiable, Equatable {
    enum Estado: CaseIterable {
        /// A permission this account may answer.
        case espera
        case marcha
        /// Every permission it waits for is an administrator's, and this account is not one.
        case otro
    }

    let id: String
    /// `nil`: a conversation the list does not bring (it is bounded).
    let chat: WireSummary?
    let estado: Estado
    /// Pending, oldest first.
    let permisos: [WireApproval]

    /// The turn running there, when the agent has told it.
    let turno: WireRunningTurn?

    /// `corren`: the running turns as pushed, which alone say what runs; `nil` (not known yet, or
    /// nobody watches them): the list's own marks.
    static func lista(_ chats: [WireSummary], corren: [WireRunningTurn]?, piden: [WireApproval],
                      permite: (WireApproval) -> Permite) -> [Trabajo] {
        let porChat = Dictionary(grouping: piden, by: \.conversation)
        let turnos = Dictionary((corren ?? []).map { ($0.conversation, $0) }, uniquingKeysWith: { $1 })
        var vistos = Set(chats.map(\.id))
        let sueltos = (piden.map(\.conversation) + (corren ?? []).map(\.conversation)).filter { vistos.insert($0).inserted }
        let todos = chats.map { ($0.id, $0 as WireSummary?) } + sueltos.map { ($0, nil) }
        return todos.compactMap { id, chat in
            let suyos = porChat[id] ?? [], turno = turnos[id]
            if suyos.isEmpty {
                guard corren == nil ? chat?.running == true : turno != nil else { return nil }
                return Trabajo(id: id, chat: chat, estado: .marcha, permisos: [], turno: turno)
            }
            // The one to answer first: what the row and the detail tell.
            let mios = suyos.filter { permite($0) != .soloAdmin }
            return Trabajo(id: id, chat: chat, estado: mios.isEmpty ? .otro : .espera, permisos: mios.isEmpty ? suyos : mios, turno: turno)
        }
    }

    /// What it is on now, in the chat's words.
    var ahora: String {
        if let p = turno?.steps.last(where: { $0.state == .running }) { return Textos.progreso(.tool, herramienta: p.name) }
        return turno?.progress.map { Textos.progreso($0, herramienta: turno?.tool) } ?? "Fogar está en ello"
    }

    /// Since when it runs, when the agent saw it start.
    var desde: Date? { turno?.since_ms.map { Date(timeIntervalSince1970: Double($0) / 1000) } }

    /// Its steps but the one running last, which `ahora` tells.
    var pasos: [WireStep] {
        var p = turno?.steps ?? []
        if let i = p.lastIndex(where: { $0.state == .running }) { p.remove(at: i) }
        return p
    }
}

extension Textos {
    static func grupoTrabajos(_ e: Trabajo.Estado) -> String {
        switch e {
        case .espera: "Te espera"
        case .marcha: "En marcha"
        case .otro: "Espera a otra persona"
        }
    }

    /// The line under «Actividad»: «1 trabajo te espera, 3 en marcha y 1 espera a otra persona.»
    static func resumenTrabajos(_ t: [Trabajo]) -> String {
        func n(_ e: Trabajo.Estado) -> Int { t.count { $0.estado == e } }
        let espera = n(.espera), marcha = n(.marcha), otro = n(.otro)
        guard !t.isEmpty else { return "Nada en marcha." }
        let resto = [marcha > 0 ? "\(marcha) en marcha" : nil,
                     otro > 0 ? "\(otro) \(otro == 1 ? "espera" : "esperan") a otra persona" : nil].compactMap { $0 }
        guard espera > 0 else { return "Nada te espera. Hay \(resto.joined(separator: " y "))." }
        let partes = [espera == 1 ? "1 trabajo te espera" : "\(espera) trabajos te esperan"] + resto
        return partes.dropLast().joined(separator: ", ") + (partes.count > 1 ? " y " : "") + partes.last! + "."
    }

    /// What a permission is for, in plain words (the command itself is in the details).
    static func paraQue(_ a: WireApproval) -> String {
        a.kind == .exec ? "Para ejecutar un comando" : "Para: \(a.title)"
    }

    /// Minutes left to answer, never less than one while there is time; `nil`: none left.
    static func minutosPara(_ fin: Date, ahora: Date) -> String? {
        let s = fin.timeIntervalSince(ahora)
        guard s > 0 else { return nil }
        return minutos(Int((s / 60).rounded(.up)))
    }

    /// «hace 2 min».
    static func hace(_ inicio: Date, ahora: Date) -> String {
        let m = Int(ahora.timeIntervalSince(inicio) / 60)
        return m < 1 ? "hace unos segundos" : "hace " + minutos(m)
    }

    private static func minutos(_ m: Int) -> String {
        m < 60 ? "\(m) min" : "\(m / 60) h" + (m % 60 > 0 ? " \(m % 60) min" : "")
    }
}
