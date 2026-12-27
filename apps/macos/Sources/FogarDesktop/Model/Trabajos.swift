import FogarWire
import Foundation

/// What Actividad follows: a conversation where Fogar is working or stopped at a permission. One
/// per conversation, only from what the agent already pushes (the list and the approvals tray).
struct Trabajo: Identifiable, Equatable {
    enum Estado: CaseIterable {
        /// A permission this account may answer.
        case espera
        case marcha
        /// Every permission it waits for is an administrator's, and this account is not one.
        case otro
    }

    let id: String
    /// `nil`: a permission of a conversation older than what the list brings.
    let chat: WireSummary?
    let estado: Estado
    /// Pending, oldest first.
    let permisos: [WireApproval]

    static func lista(_ chats: [WireSummary], piden: [WireApproval], permite: (WireApproval) -> Permite) -> [Trabajo] {
        let porChat = Dictionary(grouping: piden, by: \.conversation)
        let conocidos = Set(chats.map(\.id))
        var vistos: Set<String> = []
        let sueltos = piden.map(\.conversation).filter { !conocidos.contains($0) && vistos.insert($0).inserted }
        let todos = chats.map { ($0.id, $0 as WireSummary?) } + sueltos.map { ($0, nil) }
        return todos.compactMap { id, chat in
            let suyos = porChat[id] ?? []
            if suyos.isEmpty {
                return chat?.running == true ? Trabajo(id: id, chat: chat, estado: .marcha, permisos: []) : nil
            }
            // The one to answer first: what the row and the detail tell.
            let mios = suyos.filter { permite($0) != .soloAdmin }
            return Trabajo(id: id, chat: chat, estado: mios.isEmpty ? .otro : .espera, permisos: mios.isEmpty ? suyos : mios)
        }
    }

    /// The steps of the turn running in the open conversation, whole even when a message folded into
    /// it splits it in the thread; `nil`: nothing runs there.
    static func turnoVivo(_ entradas: [WireEntry]) -> (turno: WireTurn, pasos: [WireStep])? {
        let turnos = entradas.compactMap { if case .turn(let t) = $0 { t } else { nil } }
        guard let vivo = turnos.last(where: { $0.outcome == nil && !$0.turn_id.isEmpty }) else { return nil }
        return (vivo, turnos.filter { $0.turn_id == vivo.turn_id }.flatMap(\.steps))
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
        let m = Int((s / 60).rounded(.up))
        return m < 60 ? "\(m) min" : "\(m / 60) h" + (m % 60 > 0 ? " \(m % 60) min" : "")
    }
}
