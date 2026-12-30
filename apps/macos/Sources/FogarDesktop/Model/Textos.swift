import FogarWire
import Foundation

/// Everything the app says, in one place. Spanish, warm and direct, and only what the agent knows.
/// Sign-in failures follow the gateway's client protocol §0 (one clear sentence each).
enum Textos {
    /// A pull request's state after its badge (GitHub's words, in Spanish).
    static func github(_ e: WireGithubState) -> String {
        switch e {
        case .open: "abierta"
        case .draft: "borrador"
        case .merged: "fusionada"
        case .closed: "cerrada"
        }
    }

    struct Titular: Equatable {
        let titulo: String
        let sub: String
        let tono: Tono
    }

    /// `retirado`: `AgentLink.accesoRetirado` (the gateway withdrew this Mac's access).
    static func titular(_ state: AgentState, retirado: Bool = false) -> Titular {
        switch state {
        case .looking:
            return Titular(titulo: "Buscando al agente…", sub: "Un momento: la app está llamando al agente de este Mac.", tono: .off)
        case .notRunning:
            return Titular(titulo: "El agente no está en marcha",
                           sub: "Fogar Desktop habla con Fogar a través del agente de este Mac. Arráncalo y la app se conecta sola.",
                           tono: .bad)
        case .versionMismatch(let agente) where agente > ipcVersion:
            return Titular(titulo: "Actualiza Fogar Desktop",
                           sub: "El agente habla una versión más nueva (\(agente)) que esta app (\(ipcVersion)). Instala la app que va con ese agente.",
                           tono: .bad)
        case .versionMismatch(let agente):
            return Titular(titulo: "Actualiza el agente de Fogar",
                           sub: "Esta app habla la versión \(ipcVersion) y el agente, la \(agente). Instala el agente que va con esta app.",
                           tono: .bad)
        case .noLiveStatus:
            return Titular(titulo: "Actualiza el agente de Fogar",
                           sub: "Este agente aún no cuenta su estado en vivo a la app. Instala el agente que va con esta versión de Fogar Desktop.",
                           tono: .bad)
        case .unintelligible:
            return Titular(titulo: "La app no entiende al agente",
                           sub: "El agente ha contado algo que esta app no sabe leer. Seguramente uno de los dos está desactualizado: actualiza los dos.",
                           tono: .bad)
        case .noVerificado:
            return Titular(titulo: "No parece el agente de Fogar",
                           sub: "Algo responde en el sitio del agente, pero no está firmado como esta app. Por seguridad, la app no le cuenta nada. Reinstala Fogar Desktop con su agente.",
                           tono: .bad)
        case .refused:
            return Titular(titulo: "El agente no deja entrar a esta app",
                           sub: "El agente ha rechazado la conexión. Comprueba que la app y el agente son de la misma instalación.",
                           tono: .bad)
        case .live(let s):
            let nombre = s.gateway?.name
            switch s.phase {
            case .ready:
                let caidos = servicios(s).filter { $0.estado == .down || $0.estado == .reconnecting }
                if !caidos.isEmpty {
                    let quien = enumerar(caidos.map(\.conArticulo))
                    return Titular(titulo: "Conectado, pero \(quien) no \(caidos.count == 1 ? "responde" : "responden")",
                                   sub: "\(nombre.map { "El gateway \($0)" } ?? "El gateway") funciona y lo vuelve a intentar solo. Mientras, \(caidos.count == 1 ? "ese servicio no está" : "esos servicios no están") disponible\(caidos.count == 1 ? "" : "s").",
                                   tono: .warn)
                }
                // Degraded: it answers, badly. Same tone as its node; a down service outranks it above.
                let flojos = servicios(s).filter { $0.estado == .degraded }
                if !flojos.isEmpty {
                    let plural = flojos.count > 1
                    return Titular(titulo: "Conectado, pero \(enumerar(flojos.map(\.conArticulo))) \(plural ? "van" : "va") con problemas",
                                   sub: "\(nombre.map { "El gateway \($0)" } ?? "El gateway") funciona, pero \(plural ? "esos servicios pueden fallar o tardar" : "ese servicio puede fallar o tardar").",
                                   tono: .warn)
                }
                let quien = s.gateway.map(\.user).flatMap { $0.isEmpty ? nil : "Has iniciado sesión como \($0)." }
                return Titular(titulo: "Conectado a \(nombre ?? "tu gateway")",
                               sub: "\(quien ?? "Este Mac está unido a Fogar.") Si el gateway se reinicia, vuelve solo.", tono: .ok)
            case .connecting:
                return Titular(titulo: nombre.map { "Conectando con \($0)…" } ?? "Conectando…",
                               sub: "El agente está abriendo la sesión con el gateway.", tono: .off)
            case .reconnecting where s.link == "backoff_insecure":
                return sinTailscale(nombre)
            case .reconnecting:
                return Titular(titulo: nombre.map { "Reconectando con \($0)" } ?? "Reconectando",
                               sub: "El gateway no responde. El agente lo vuelve a intentar solo, cada vez más espaciado.", tono: .warn)
            case .notPaired where retirado:
                // Gateway M19 close 4200 (or 4010): the agent deleted the dead key. Without this
                // the person lands on the sign-in screen with no idea why.
                return Titular(titulo: "Se retiró el acceso a este Mac",
                               sub: "El gateway ya no reconoce a este Mac: le han retirado el acceso. Para volver a usar Fogar aquí, inicia sesión otra vez con tu cuenta.",
                               tono: .bad)
            case .notPaired:
                return Titular(titulo: "Aún no has iniciado sesión en este Mac",
                               sub: "Inicia sesión con tu cuenta de Fogar para que el gateway de tu casa reconozca este Mac.", tono: .off)
            case .parked:
                return parked(s.link, nombre)
            case .stopping:
                return Titular(titulo: "El agente se está deteniendo", sub: "Cuando vuelva a arrancar, la app se conecta sola.", tono: .off)
            }
        }
    }

    /// `parked_*`: retrying would loop, so the agent waits (LinkState::Parked).
    private static func parked(_ link: String, _ nombre: String?) -> Titular {
        let gw = nombre ?? "el gateway"
        switch link {
        case "parked_agent_refused":
            return Titular(titulo: "El gateway no acepta a este Mac",
                           sub: "El gateway rechaza el agente que pide este Mac. Revisa la ficha de este Mac en el gateway; después pulsa Reconectar.",
                           tono: .bad)
        case "parked_repair":
            return Titular(titulo: "Hay que volver a iniciar sesión",
                           sub: "\(nombre.map { "El gateway \($0)" } ?? "El gateway") ya no reconoce la sesión de este Mac. Cierra sesión en Ajustes y vuelve a iniciarla.",
                           tono: .bad)
        case "parked_missing_scope":
            // Gateway 5.0 close 4011: the key still works but lacks `conversations:write`; retrying
            // by itself never helps, so only the person's «Reconectar» does it (spec §13).
            return Titular(titulo: "Este Mac no tiene permiso",
                           sub: "Este Mac no tiene permiso para conversar con Fogar. Pide a quien administra Fogar que se lo dé y pulsa Reconectar.",
                           tono: .bad)
        case "parked_upgrade_client":
            // Gateway 5.0 close 4003: this client's protocol is not supported; retrying by itself never helps; the person may press Reconectar.
            return Titular(titulo: "Hay que actualizar Fogar Desktop",
                           sub: "El gateway habla una versión nueva. Actualiza Fogar Desktop; si ya lo hiciste, pulsa Reconectar.",
                           tono: .bad)
        default:
            return Titular(titulo: "El agente se ha parado",
                           sub: "La conexión con \(gw) falló por un error del propio agente. Reiniciar el agente puede arreglarlo; si vuelve a pasar, hay que corregirlo.",
                           tono: .bad)
        }
    }

    /// A service behind the gateway, as the headlines name it.
    struct Servicio: Equatable, Identifiable {
        let id: String
        let nombre: String
        /// Inside a sentence: «la voz», «OpenClaw».
        let conArticulo: String
        let estado: WireService
    }

    /// The services behind the gateway this person may see: OpenClaw only for an administrator
    /// (the agent only knows it while one watches the home's state), transcription and voice for all.
    static func servicios(_ s: WireStatus) -> [Servicio] {
        var l: [Servicio] = []
        if s.account?.admin == true {
            l.append(Servicio(id: "orchestrator", nombre: "OpenClaw", conArticulo: "OpenClaw", estado: s.orchestrator))
        }
        l.append(Servicio(id: "stt", nombre: "Transcripción", conArticulo: "la transcripción", estado: s.transcriber))
        l.append(Servicio(id: "tts", nombre: "Voz", conArticulo: "la voz", estado: s.tts))
        return l
    }

    static func tono(_ e: WireService) -> Tono {
        switch e {
        case .up: .ok
        case .degraded, .reconnecting: .warn
        case .down: .bad
        case .unknown: .off
        }
    }

    /// What a service node says under its name.
    static func servicio(_ e: WireService) -> String {
        switch e {
        case .up: "funciona"
        case .degraded: "con problemas"
        case .reconnecting: "no responde, reconectando"
        case .down: "no responde"
        case .unknown: "sin noticias"
        }
    }

    /// «la voz», «la transcripción y la voz», «OpenClaw, la transcripción y la voz».
    static func enumerar(_ partes: [String]) -> String {
        guard let ultima = partes.last, partes.count > 1 else { return partes.first ?? "" }
        return partes.dropLast().joined(separator: ", ") + " y " + ultima
    }

    /// The account's role as the web says it.
    static func rol(_ role: String) -> String {
        switch role {
        case "owner": "Dueño"
        case "admin": "Administrador"
        case "member": "Miembro"
        default: role
        }
    }

    /// The account's name: the person's name, else their user, else a plain «Tu cuenta».
    static func nombreCuenta(_ s: WireStatus) -> String {
        [s.account?.display_name, s.account?.username, s.gateway?.user]
            .compactMap { $0 }.first { !$0.isEmpty } ?? "Tu cuenta"
    }

    /// The account's second line: the home (or the gateway) and the role.
    static func detalleCuenta(_ s: WireStatus) -> String {
        let casa = s.account.flatMap { $0.home.isEmpty ? nil : $0.home } ?? s.gateway?.name
        let papel = s.account.map { Textos.rol($0.role) }
        return [casa, papel].compactMap { $0 }.joined(separator: " · ")
    }

    /// The home's state read failed (IPC v9 `system_state` error), one sentence each.
    static func falloCasa(_ e: WireSystemStateError) -> String {
        switch e {
        case .tooLarge: "El estado del gateway no cabe en lo que el agente puede pasar a la app. Se vuelve a intentar en un rato."
        case .unavailable: "El gateway no ha dado su estado en la última lectura. Se vuelve a pedir solo."
        case .forbidden: "El gateway ya no deja a esta cuenta ver su estado."
        }
    }

    /// The watch was refused (`action_refused`).
    static func rechazoCasa(_ r: WireActionRefusal) -> String {
        switch r {
        case .missingScope, .agentNotAllowed: "El agente de este Mac no enseña el estado del gateway con esta cuenta."
        case .notReady: "El estado del gateway llegará cuando el agente esté conectado."
        case .busy, .noHistoryId, .limitReached, .notWaiting: "El agente está ocupado. Vuelve a esta pantalla en un momento."
        }
    }

    static func autenticacion(_ check: WirePeerCheck) -> String {
        switch check {
        case .sameSigner: "Firmada por el mismo firmante que el agente"
        case .uidOnly: "Solo por tu usuario del Mac (sin comprobar la firma)"
        }
    }

    static func arranque(_ mode: String) -> String {
        switch mode {
        case "normal": "Normal"
        case "safe": "Modo seguro"
        default: mode
        }
    }

    /// What the gateway's own machine runs: the only way to give someone a password.
    static func ponerProvisional(_ usuario: String) -> String { "fogar-gw users reset-password \(usuario)" }

    /// One sentence per `login_failed` reason (gateway client protocol §0).
    static func fallo(_ f: WireLoginFailure) -> String {
        switch f {
        case .badAddress: "Esa dirección no parece válida. Escribe algo como https://casa.ejemplo.com o casa.tu-red.ts.net."
        case .needsSecureAddress: "Esa dirección es de tu red de casa: la contraseña viajaría sin cifrar. Usa la dirección https:// del gateway o la de Tailscale (termina en .ts.net)."
        case .badCredentialsInput: "Escribe tu usuario y tu contraseña."
        case .unreachable: "No llego a esa dirección. Comprueba que el gateway está encendido y que este Mac está en Tailscale o tiene internet."
        case .notAGateway: "En esa dirección responde algo, pero no es un gateway de Fogar."
        case .invalidCredentials: "Usuario o contraseña incorrectos."
        case .insecureTransport: "El gateway no acepta la contraseña por esta vía. Usa su dirección https:// o la de Tailscale."
        case .tooManyAttempts: "Demasiados intentos. Espera un poco y vuelve a probar."
        case .gatewayError: "El gateway ha fallado al iniciar sesión. Prueba otra vez."
        case .storageFailed: "No se pudo guardar la sesión en el Llavero."
        case .alreadySignedIn: "Este Mac ya tiene una sesión iniciada. Ciérrala primero en Ajustes."
        case .passwordChangeRequired: "Esa contraseña es provisional. Elige la tuya para entrar."
        case .passwordChangeOnDevice: "La contraseña está bien, pero es de antes y no sirve en un dispositivo nuevo hasta que la cambies. Cámbiala donde ya hayas entrado, aquí o en la web. Si no puedes, hace falta una provisional: pídesela a quien lleva el gateway o, si eres tú, ponla en su ordenador con \(ponerProvisional("tu-usuario"))"
        case .passwordUnchanged: "Es la misma que tenías. Elige otra."
        case .busy: "Ya hay un inicio de sesión en marcha. Espera a que termine."
        }
    }

    /// Choosing one's own password at sign-in. Without a clear answer (nil too) it may have changed.
    static func falloElegir(_ f: WireLoginFailure?) -> String {
        switch f {
        case nil, .gatewayError, .invalidCredentials, .storageFailed, .passwordChangeRequired:
            "No se sabe si la contraseña ha cambiado. Cierra esto y prueba a entrar con la nueva; si no vale, repite con la provisional."
        case let f?: fallo(f)
        }
    }

    /// The agent never got to try, or it is not known.
    static func falloElegir(_ e: CommandError) -> String {
        e == .noAnswer || e == .unexpected ? falloElegir(WireLoginFailure?.none) : fallo(e)
    }

    /// Who is signed in, and where: the person (when the gateway named them) and the home.
    static func cuenta(_ g: WireGateway) -> String {
        let donde = "\(g.name) (\(sinEsquema(g.address)))"
        return g.user.isEmpty ? "Sesión iniciada en \(donde)" : "Sesión de \(g.user) en \(donde)"
    }

    /// After `logged_out`: the account is gone from this Mac either way.
    static func sesionCerrada(gatewayAlcanzado: Bool) -> String {
        gatewayAlcanzado
            ? "Sesión cerrada."
            : "Sesión cerrada en este Mac. El gateway no contestó: quita este dispositivo desde la web si hace falta."
    }

    static func fallo(_ e: CommandError) -> String {
        switch e {
        case .agentNotRunning: "El agente no está en marcha. Arráncalo y vuelve a probar."
        case .versionMismatch: "El agente habla otra versión que esta app. Actualiza el que esté atrasado."
        case .refused: "El agente no deja hacer esto desde esta app: no está firmada por el mismo firmante que el agente."
        case .noAnswer: "El agente no ha contestado a tiempo. Prueba otra vez."
        case .unexpected: "El agente ha contestado algo que esta app no esperaba. Prueba otra vez."
        case .notOurAgent: "Lo que responde en el sitio del agente no está firmado como esta app: no le he enviado nada."
        case .sessionNotDeleted: "No se pudo borrar la sesión del Llavero. Vuelve a intentarlo."
        }
    }

    /// `refused` on reconnect: either the pause ended meanwhile or this app is not signed.
    static func falloReconectar(_ e: any Error) -> String {
        switch (e as? CommandError) ?? .unexpected {
        case .refused: "El agente no ha reconectado: o ya no estaba en pausa, o esta app no está firmada por el mismo firmante que el agente."
        case let other: fallo(other)
        }
    }

    /// The search for gateways is open to any app: a refusal there is not about signing.
    static func falloBusqueda(_ e: CommandError) -> String {
        switch e {
        case .refused: "Este agente todavía no sabe buscar gateways. Escribe la dirección aquí abajo."
        default: fallo(e)
        }
    }

    static func fallo(_ e: any Error) -> String {
        fallo((e as? CommandError) ?? .unexpected)
    }

    /// The agent sent nothing: this Mac's key would have travelled in clear text.
    static func sinTailscale(_ nombre: String?) -> Titular {
        Titular(titulo: "Sin conexión con \(nombre ?? "Fogar")",
                sub: "Tailscale no encuentra el equipo de Fogar. Mira que ese equipo esté encendido y que Tailscale esté activo en él y en este Mac. Mientras tanto no se envía tu clave: iría sin cifrar.", tono: .bad)
    }

    /// «desde hace 5 min»
    static func desde(_ date: Date, ahora: Date = Date()) -> String {
        let s = max(0, Int(ahora.timeIntervalSince(date)))
        switch s {
        case ..<60: return "desde hace un momento"
        case ..<3600: return "desde hace \(s / 60) min"
        case ..<86_400: return "desde hace \(s / 3600) h \(s % 3600 / 60) min"
        default: return "desde hace \(s / 86_400) d"
        }
    }
}
