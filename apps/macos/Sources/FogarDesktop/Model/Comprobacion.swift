import FogarWire
import Foundation
import Observation

/// What Conexión asks the gateway itself, over the same path everything else uses: whether it
/// answers, whether a voice service is off (the agent only knows that it does not answer), and
/// Home Assistant. Lives as long as its page.
@Observable
final class Comprobacion {
    nonisolated struct Voz: Decodable, Equatable, Sendable {
        nonisolated struct Servicio: Decodable, Equatable, Sendable {
            let provider: String?
            var apagado: Bool { provider == "off" }
        }
        let stt: Servicio?
        let tts: Servicio?
    }

    private nonisolated struct Casa: Decodable { let status: String? }

    private(set) var voz: Voz?
    /// `ready`, `syncing`, `disconnected`, `unavailable`, `auth_invalid`, `disabled`.
    private(set) var casa: String?
    private(set) var mirando = false
    /// How the last «Volver a comprobar» ended.
    private(set) var aviso: String?
    private(set) var fallo: String?
    @ObservationIgnored private let pasarela: Pasarela

    init(_ p: Pasarela) { pasarela = p }

    /// `pedido`: the person asked, so it says how it went.
    func mirar(casa veCasa: Bool, estado veEstado: Bool, pedido: Bool) async {
        guard !mirando else { return }
        mirando = pedido
        aviso = nil
        fallo = nil
        defer { mirando = false }
        do {
            if pedido { try await pasarela.pedir(.me) }
            // Asked apart: without one of them the rest still counts.
            let v = veEstado ? try? await pasarela.leer(Voz.self, .speech) : nil
            let c = veCasa ? try? await pasarela.leer(Casa.self, .house).status : nil
            if v != voz { voz = v }
            if c != casa { casa = c }
            if pedido { aviso = "Comprobado ahora mismo." }
        } catch {
            fallo = error == .sinConexion ? "Sigue sin conexión. Fogar lo vuelve a intentar solo." : error.texto
        }
    }
}

extension Textos {
    /// Conexión's headline: does it work, and what can be done meanwhile. Only what is known to
    /// work is promised.
    static func conexion(_ state: AgentState, retirado: Bool, voz: Comprobacion.Voz?, casa: String?) -> Titular {
        guard case .live(let s) = state else { return titular(state, retirado: retirado) }
        let nombre = s.gateway?.name ?? "Fogar"
        if s.link == "backoff_insecure" { return sinTailscale(nombre) }
        if s.phase == .reconnecting {
            return Titular(titulo: "Sin conexión con \(nombre)",
                           sub: "Puedes leer lo que ya está aquí. Para escribir o hablar, espera a que vuelva.", tono: .bad)
        }
        guard s.phase == .ready else { return titular(state, retirado: retirado) }
        let sttFuera = voz?.stt?.apagado == true, ttsFuera = voz?.tts?.apagado == true
        func cae(_ e: WireService, _ fuera: Bool) -> Bool { !fuera && (e == .down || e == .reconnecting) }
        let sttCae = cae(s.transcriber, sttFuera), ttsCae = cae(s.tts, ttsFuera)
        let manda = s.account?.permissions.contains("house.control") == true && casa == "ready"
        let puede = [s.read_only ? "leer" : "escribir", s.transcriber == .up && !sttFuera ? "dictar" : nil,
                     s.tts == .up && !ttsFuera ? "escuchar" : nil, manda ? "manejar la casa" : nil].compactMap { $0 }
        let puedes = "Puedes \(enumerar(puede))."
        if s.orchestrator == .down || s.orchestrator == .reconnecting {
            return Titular(titulo: "OpenClaw no responde", sub: "Fogar no puede contestar hasta que vuelva. Lo intenta solo.", tono: .bad)
        }
        if sttCae && ttsCae {
            return Titular(titulo: "La transcripción y la voz de \(nombre) no responden",
                           sub: "\(puedes) No podrás dictar ni escuchar las respuestas hasta que vuelvan.", tono: .bad)
        }
        if ttsCae {
            return Titular(titulo: "La voz de \(nombre) no responde", sub: "\(puedes) No podrás escuchar las respuestas hasta que vuelva.", tono: .bad)
        }
        if sttCae {
            return Titular(titulo: "La transcripción de \(nombre) no responde", sub: "\(puedes) No podrás dictar hasta que vuelva.", tono: .bad)
        }
        if casa == "unavailable" || casa == "auth_invalid" {
            return Titular(titulo: "Home Assistant no responde", sub: "\(puedes) No podrás manejar la casa hasta que vuelva.", tono: .bad)
        }
        if s.read_only {
            return Titular(titulo: "Este Mac solo puede leer", sub: "Tu cuenta no tiene permiso para escribir a Fogar desde aquí.", tono: .warn)
        }
        if sttFuera {
            return Titular(titulo: "La transcripción está apagada",
                           sub: "\(puedes) Nadie puede dictar ni hablarle a Fogar hasta que alguien la encienda en Voz.", tono: .warn)
        }
        if ttsFuera {
            return Titular(titulo: "La voz de Fogar está apagada", sub: "\(puedes) Las respuestas llegan solo en texto.", tono: .warn)
        }
        let flojos = servicios(s).filter { $0.estado == .degraded }
        if !flojos.isEmpty {
            let quien = enumerar(flojos.map(\.conArticulo))
            return Titular(titulo: quien.prefix(1).uppercased() + quien.dropFirst() + (flojos.count > 1 ? " van" : " va") + " con problemas",
                           sub: "Puede fallar o tardar. Lo demás funciona.", tono: .warn)
        }
        // «Todo» only when all of it answers: without the permission to see the state, OpenClaw is not known.
        let seguro = s.orchestrator == .up && (sttFuera || s.transcriber == .up) && (ttsFuera || s.tts == .up)
        return Titular(titulo: seguro ? "Todo funciona" : "Conectado a \(nombre)", sub: puedes, tono: .ok)
    }

    /// Home Assistant's state: the live one over `leido`, which is from when the page opened.
    static func estadoCasa(vivo: EstadoSistema.HomeAssistant?, leido: String?) -> String? {
        guard let conectada = vivo?.connected else { return leido }
        guard conectada else { return "disconnected" }
        // A gateway that does not tell the tunnel: connected now wins over a cut read before.
        return vivo?.tunnel?.valor?.status ?? (leido == "disconnected" ? nil : leido) ?? "syncing"
    }

    /// Under the home's name in the drawing.
    static func casaConectada(_ estado: String?, desde: Date?, ahora: Date = Date()) -> String {
        switch estado {
        case "ready", "syncing": desde.map { "Conectada \(Textos.desde($0, ahora: ahora))" } ?? "Conectada"
        case "unavailable", "auth_invalid": "Home Assistant no responde"
        case "disconnected", "disabled": "Sin Home Assistant conectado"
        default: ""
        }
    }
}
