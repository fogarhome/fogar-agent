import FogarWire
import Foundation

/// The chat list's sections, top to bottom: what waits for the person, what Fogar is on, and then
/// the groups as always. A chat is in one place only: the first that fits it.
struct SeccionChats: Identifiable, Equatable {
    enum Tipo: Hashable { case espera, marcha, grupo(String?) }
    let tipo: Tipo
    let conversaciones: [WireSummary]
    var id: Tipo { tipo }
}

extension Conversacion {
    /// `piden`: pending permissions by conversation. Offline nothing is known to wait or to be
    /// running, so everything is in its group.
    static func seccionesChats(_ lista: [WireSummary], catalogo: [String]?, piden: [String: Int],
                               enLinea: Bool) -> [SeccionChats] {
        let espera = enLinea ? lista.filter { piden[$0.id] != nil } : []
        let marcha = enLinea ? lista.filter { $0.running && piden[$0.id] == nil } : []
        let arriba = Set((espera + marcha).map(\.id))
        let subidos = Set((espera + marcha).map(\.group))
        let resto = secciones(lista.filter { !arriba.contains($0.id) }, catalogo: catalogo)
            // Empty only because its chats are above: not an empty group.
            .filter { !$0.conversaciones.isEmpty || $0.grupo != nil && !subidos.contains($0.grupo) }
            .map { SeccionChats(tipo: .grupo($0.grupo), conversaciones: $0.conversaciones) }
        return [SeccionChats(tipo: .espera, conversaciones: espera), SeccionChats(tipo: .marcha, conversaciones: marcha)]
            .filter { !$0.conversaciones.isEmpty } + resto
    }
}

extension Textos {
    static func seccion(_ t: SeccionChats.Tipo, conGrupos: Bool) -> String {
        switch t {
        case .espera: "Te espera"
        case .marcha: "En marcha"
        case .grupo(let g): g ?? (conGrupos ? sinGrupo : "Los demás")
        }
    }

    static func pidePermiso(_ n: Int) -> String { n == 1 ? "Pide permiso" : "Pide \(n) permisos" }

    /// When a chat last moved, as short as the list needs: «12:40», «ayer», «lun», «20 dic».
    static func cuando(_ s: String, ahora: Date = .now, calendario: Calendar = .current) -> String? {
        guard let d = fecha(s) else { return nil }
        let dias = calendario.dateComponents([.day], from: calendario.startOfDay(for: d),
                                             to: calendario.startOfDay(for: ahora)).day ?? 0
        var estilo = estiloChat
        estilo.calendar = calendario
        estilo.timeZone = calendario.timeZone
        return switch dias {
        case ...0: d.formatted(estilo.hour().minute())
        case 1: "ayer"
        case ..<7: d.formatted(estilo.weekday(.abbreviated))
        case ..<330: d.formatted(estilo.day().month(.abbreviated))
        default: d.formatted(estilo.month(.abbreviated).year())
        }
    }

    /// The calendar and its zone are set on a copy per call: the Mac's may change.
    private static let estiloChat = Date.FormatStyle(locale: Locale(identifier: "es_ES"))
}
