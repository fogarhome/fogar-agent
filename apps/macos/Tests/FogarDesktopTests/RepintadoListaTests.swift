import FogarWire
import Foundation
import Testing
@testable import FogarDesktop

// The list of chats and the box's panel beside a reply that is arriving: no `body` of theirs runs
// for a token, and each still follows what it shows. On the bench of `CuerposPorPantalla`.

#if DEBUG
extension CuerposPorPantalla.Banco {
    /// The bodies that run while `n` tokens arrive, checked to have arrived.
    func llegan(_ p: Pantalla, tokens n: Int = 40) async -> [String: Int] {
        let trozos = RepintadoPorToken.trocear(String(RepintadoPorToken.respuesta().prefix(800)), en: n)
        let cuerpos = await contar(p, "trocitos") {
            for (i, t) in trozos.enumerated() {
                link.recibir(RepintadoPorToken.parche(i + 1, t))
                await pintar()
            }
        }
        var texto: String?
        if case .turn(let t)? = conv.vista?.entries.last { texto = t.reply }
        #expect(texto == trozos.joined(), "every token was taken")
        return cuerpos
    }

    /// The bodies that run after `r` comes.
    func llega(_ p: Pantalla, _ suceso: String, _ r: WireResponse) async -> [String: Int] {
        await contar(p, suceso) {
            link.recibir(r)
            await pintar(.milliseconds(300))
        }
    }
}

@Suite(.serialized, .sinCompetir) struct RepintadoLista {
    typealias Banco = CuerposPorPantalla.Banco
    typealias Escena = RepintadoPorToken

    /// The reply under way, and what waits behind it.
    static func abierta(_ cola: [WireMessage] = [], agentes: [String] = [], porDefecto: String? = nil) -> WireResponse {
        .conversation(vista(entradas: Escena.conversacion(reply: "").entries + cola.map { .message($0) },
                            activity: .awaitingReply, agentes: agentes, porDefecto: porDefecto))
    }

    /// The bench's chats, with one of them changed.
    static func chats(_ i: Int, _ titulo: String, enMarcha: Bool = false) -> WireResponse {
        .conversations(WireConversations(conversations: (1...30).map { n in
            n == i ? resumen("c\(n)", titulo, enMarcha: enMarcha) : resumen("c\(n)", "Conversación \(n)", enMarcha: n < 3)
        }, state: .ready))
    }

    @Test func unTrocitoNoTocaLaListaNiElPanel() async throws {
        let b = try await Banco(.chat)
        defer { b.cerrar() }
        let n = await b.llegan(.chat)
        for v in ["ListaConversaciones", "FilaConversacion", "BotonNueva", "PanelCaja"] {
            #expect(n[v, default: 0] == 0, "\(v) ran for a token")
        }
    }

    @Test func laListaSigueLoSuyo() async throws {
        let b = try await Banco(.chat)
        defer { b.cerrar() }

        var n = await b.llega(.chat, "titulo", Self.chats(5, "Otro nombre"))
        #expect(n["FilaConversacion", default: 0] > 0, "a chat was renamed")

        n = await b.llega(.chat, "en_marcha", Self.chats(5, "Otro nombre", enMarcha: true))
        #expect(n["ListaConversaciones", default: 0] > 0)
        #expect(n["GlifoLinea", default: 0] > 0, "its row says it is under way")

        n = await b.llega(.chat, "agentes", Self.abierta(agentes: ["Cocina", "Salon"], porDefecto: "Cocina"))
        #expect(n["BotonNueva", default: 0] > 0, "there are agents to choose")
        n = await b.llega(.chat, "por_defecto", Self.abierta(agentes: ["Cocina", "Salon"], porDefecto: "Salon"))
        #expect(n["BotonNueva", default: 0] > 0, "another default agent")

        n = await b.llega(.chat, "otro_chat", .conversation(vista(entradas: [.message(mensaje("Buenas"))], id: "c3")))
        #expect(b.conv.cabecera?.id == "c3")
        #expect(n["ListaConversaciones", default: 0] > 0, "another chat is the open one")
        #expect(n["PanelCaja", default: 0] > 0)

        n = await b.llega(.chat, "nuevo", .conversation(vista(id: nil)))
        #expect(n["BotonNueva", default: 0] > 0, "already new: nothing to start")
    }

    @Test func elPanelSigueLoSuyo() async throws {
        let b = try await Banco(.chat)
        defer { b.cerrar() }

        var n = await b.llega(.chat, "entra_en_cola", Self.abierta([mensaje("¿Y el pasillo?", .pending)]))
        #expect(n["PanelCaja", default: 0] > 0)
        #expect(n["FilaPendiente", default: 0] > 0, "the message that waits is on show")
        n = await b.llega(.chat, "sale_de_la_cola", Self.abierta())
        #expect(n["PanelCaja", default: 0] > 0, "it left")
        #expect(b.conv.resumen.pendientes.isEmpty)

        n = await b.llega(.chat, "permiso", .approvals(WireApprovals(items: [CuerposPorPantalla.permiso("p1", "c1")], can_approve_high: true)))
        #expect(n["PermisoEnChat", default: 0] > 0, "this chat asks for permission")
        #expect(n["ListaConversaciones", default: 0] > 0, "its row goes to «Te espera»")
        n = await b.llega(.chat, "sin_permiso", .approvals(WireApprovals(items: [], can_approve_high: true)))
        #expect(n["PanelCaja", default: 0] > 0)
    }

    // MARK: The formatters kept, against the formulas before

    static func caducaAntes(_ s: String?) -> Date? {
        guard let s else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    static func cuandoAntes(_ s: String, ahora: Date, calendario: Calendar) -> String? {
        guard let d = Textos.fecha(s) else { return nil }
        let dias = calendario.dateComponents([.day], from: calendario.startOfDay(for: d),
                                             to: calendario.startOfDay(for: ahora)).day ?? 0
        let estilo = Date.FormatStyle(locale: Locale(identifier: "es_ES"), calendar: calendario, timeZone: calendario.timeZone)
        return switch dias {
        case ...0: d.formatted(estilo.hour().minute())
        case 1: "ayer"
        case ..<7: d.formatted(estilo.weekday(.abbreviated))
        case ..<330: d.formatted(estilo.day().month(.abbreviated))
        default: d.formatted(estilo.month(.abbreviated).year())
        }
    }

    static func empezoAntes(_ iso: String?) -> String {
        Textos.fechaGateway(iso?.replacing(/\.\d+/, with: ""))?.formatted(.dateTime.day().month(.abbreviated).hour().minute().locale(Locale(identifier: "es_ES"))) ?? "—"
    }

    /// 2026-12-23 09:00 UTC.
    static let ahora = Date(timeIntervalSince1970: 1_798_016_400)

    /// Two days ahead to three years ago, the last week every few hours, in every way a gateway
    /// writes a date; and what is not one.
    static let fechas: [String] = {
        let f = ISO8601DateFormatter()
        let horas = Array(stride(from: -48.0, to: 200, by: 7.3)) + Array(stride(from: 200.0, to: 26_000, by: 211))
        let base = horas.map { f.string(from: ahora.addingTimeInterval(-$0 * 3600)) }
        return base.flatMap { s -> [String] in
            let sinZona = String(s.dropLast())
            return [s, sinZona + "+00:00", sinZona + "+05:30", sinZona + ".250Z", sinZona + ".123456-08:00", sinZona + ".123456789Z", sinZona]
        } + ["", " ", "x", "mañana", "2026-12-22", "2026-13-40T10:00:00Z", "2026-12-22T25:61:00Z", "2026-12-22T10:00Z",
             "2026-12-22T10:00:00.Z", "2026-12-22 10:00:00Z", "2026-02-30T10:00:00Z", "1798016400"]
    }()

    @Test func lasFechasDicenLoMismoQueAntes() throws {
        #expect(Bandeja.caduca(nil) == nil)
        #expect(Textos.empezo(nil) == "—")
        for s in Self.fechas {
            #expect(Bandeja.caduca(s) == Self.caducaAntes(s), "\(s)")
            #expect(Textos.empezo(s) == Self.empezoAntes(s), "\(s)")
        }
        // One calendar after another in the same loop: nothing of the one before may stay.
        var calendarios: [Calendar] = []
        for z in ["Europe/Madrid", "America/Los_Angeles", "Asia/Kolkata", "Pacific/Kiritimati"] {
            for id in [Calendar.Identifier.gregorian, .buddhist] {
                var c = Calendar(identifier: id)
                c.timeZone = try #require(TimeZone(identifier: z))
                calendarios.append(c)
            }
        }
        for s in Self.fechas {
            for c in calendarios {
                #expect(Textos.cuando(s, ahora: Self.ahora, calendario: c) == Self.cuandoAntes(s, ahora: Self.ahora, calendario: c),
                        "\(s) \(c.identifier) \(c.timeZone.identifier)")
            }
        }
    }
}
#endif
