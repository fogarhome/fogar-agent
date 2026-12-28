import FogarWire
import Foundation
import Observation

nonisolated struct EstadoOpenClaw: Decodable, Equatable, Sendable {
    let state: String?
    var reconnect_attempts: Int?
}

nonisolated struct AgenteEjecuta: Decodable, Equatable, Sendable {
    let agent: String
    /// `none`, `sandbox`, `server` or `node`; `files`: `none`, `sandbox` or `server`.
    let terminal: String?
    let files: String?
}

nonisolated struct EjecucionAgentes: Decodable { let agents: [AgenteEjecuta] }

nonisolated struct Aislamiento: Decodable, Equatable, Sendable {
    /// A setting's value: OpenClaw mixes words and booleans, and `null` is «not set».
    enum Valor: Decodable, Equatable, Sendable {
        case si(Bool), palabra(String), nada
        init(from decoder: any Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let b = try? c.decode(Bool.self) { self = .si(b) } else if let s = try? c.decode(String.self) { self = .palabra(s) } else { self = .nada }
        }
    }

    struct Ajuste: Decodable, Equatable, Sendable {
        let key: String
        let current: Valor?
        let proposed: Valor?
        var cerrado: Bool { current != nil && current == proposed }
    }

    let settings: [Ajuste]
    let applied: Bool?
    var cerrado: Bool { settings.allSatisfy(\.cerrado) }
}

nonisolated struct PluginFogar: Decodable, Equatable, Sendable {
    struct Version: Decodable, Equatable, Sendable {
        let version: String
        let published_at: String?
        let notes: String?
    }

    struct Permisos: Decodable, Equatable, Sendable {
        let tools: [String]?
        let other: [String]?
    }

    struct Trabajo: Decodable, Equatable, Sendable {
        let version: String
        /// `installing`, `done` or `failed`.
        let status: String
        let reason: String?
        let consent: Permisos?
    }

    let installed: String?
    let latest: String?
    let available: [Version]?
    let can_install: Bool?
    let reason: String?
    let job: Trabajo?
    let checked_at: String?
    let warning: String?

    var instalando: Bool { job?.status == "installing" }
    /// What an install that stopped for it would let the agent do; only that same version's.
    var porAceptar: (version: String, permisos: Permisos)? {
        guard let job, job.status == "failed", job.reason == "consent_required", let c = job.consent, installed != job.version else { return nil }
        return (job.version, c)
    }

    /// The version whose commands are copied to a terminal; only digits and dots ever get there.
    var paraInstalarAMano: String? {
        latest.flatMap { $0.wholeMatch(of: /[0-9]+(\.[0-9]+)*/) == nil ? nil : $0 }
    }
}

/// Ajustes › Orquestador. Each part reads and fails alone. Lives as long as its page.
@Observable
final class Orquestador {
    /// What a part is: not read yet, read, or why not (keeping what was read before).
    struct Parte<T: Equatable>: Equatable {
        var valor: T?
        var fallo: String?
    }

    enum Tarea: Equatable { case reconectar, aislar, comprobar, instalar }

    private(set) var openclaw = Parte<EstadoOpenClaw>()
    private(set) var agentes = Parte<[AgenteEjecuta]>()
    private(set) var aislamiento = Parte<Aislamiento>()
    private(set) var plugin = Parte<PluginFogar>()
    private(set) var tarea: Tarea?
    /// The last question about OpenClaw did not even reach the gateway.
    private(set) var incomunicado = false
    private(set) var avisoConexion: String?
    private(set) var falloConexion: String?
    private(set) var falloAislar: String?
    private(set) var falloPlugin: String?
    /// «Ahora no»: the box of that install's permissions goes away until another one asks.
    var permisosRechazados = false
    @ObservationIgnored private let pasarela: Pasarela

    init(_ p: Pasarela) { pasarela = p }


    func cargar() async {
        async let a: Void = leerOpenClaw()
        async let b: Void = leerAgentes()
        async let c: Void = leerAislamiento()
        async let d: Void = leerPlugin()
        _ = await (a, b, c, d)
    }

    func leerOpenClaw() async {
        do {
            poner(\.openclaw, try await pasarela.leer(EstadoOpenClaw.self, .orchestrator))
            incomunicado = false
        } catch {
            openclaw.fallo = error.texto
            incomunicado = error == .sinConexion || error == .sinAgente
        }
    }

    /// OpenClaw now: the live state before the page's own reading, and nothing (`nil`) when the
    /// gateway itself cannot be reached, however well it was before.
    func estado(vivo: WireService?, conectado: Bool) -> WireService? {
        guard conectado, !incomunicado else { return nil }
        return vivo ?? openclaw.valor.map { EstadoSistema.Servicio(state: $0.state, last_error: nil, provider: nil).estado }
    }

    func leerAgentes() async {
        do { poner(\.agentes, try await pasarela.leer(EjecucionAgentes.self, .orchestratorAgents).agents) } catch { agentes.fallo = Textos.orquestador(error) }
    }

    func leerAislamiento() async {
        do { poner(\.aislamiento, try await pasarela.leer(Aislamiento.self, .isolation)) } catch { aislamiento.fallo = Textos.orquestador(error) }
    }

    func leerPlugin() async {
        do { poner(\.plugin, try await pasarela.leer(PluginFogar.self, .plugin)) } catch { plugin.fallo = Textos.orquestador(error) }
    }

    private func poner<T: Equatable>(_ k: ReferenceWritableKeyPath<Orquestador, Parte<T>>, _ v: T) {
        let nueva = Parte(valor: v)
        if self[keyPath: k] != nueva { self[keyPath: k] = nueva }
    }

    /// While an install runs, its progress; called by the page, so it stops when the page goes.
    func seguirInstalacion() async {
        var fallos = 0
        while plugin.valor?.instalando == true, !Task.isCancelled {
            try? await Task.sleep(for: Pasarela.espera(fallos: fallos))
            if Task.isCancelled { return }
            await leerPlugin()
            fallos = plugin.fallo == nil ? 0 : fallos + 1
        }
    }

    func reconectar() async {
        guard tarea == nil else { return }
        tarea = .reconectar
        defer { tarea = nil }
        avisoConexion = nil
        falloConexion = nil
        nonisolated struct R: Decodable { let accepted: Bool? }
        do {
            let r = try await pasarela.leer(R.self, .orchestratorReconnect)
            avisoConexion = r.accepted == false ? "Ya estaba conectado." : "Reconectando. Tarda unos segundos."
        } catch { falloConexion = Textos.orquestador(error) }
        await leerOpenClaw()
    }

    func aislar() async {
        guard tarea == nil else { return }
        tarea = .aislar
        defer { tarea = nil }
        falloAislar = nil
        do { poner(\.aislamiento, try await pasarela.leer(Aislamiento.self, .isolationSet, cuerpo: ["confirm": true])) } catch {
            falloAislar = Textos.orquestador(error)
            await leerAislamiento() // it may have been saved
            if error.incierta, aislamiento.fallo == nil, aislamiento.valor?.cerrado == true { falloAislar = nil }
        }
    }

    func comprobar() async {
        guard tarea == nil else { return }
        tarea = .comprobar
        defer { tarea = nil }
        falloPlugin = nil
        do { poner(\.plugin, try await pasarela.leer(PluginFogar.self, .pluginCheck)) } catch { falloPlugin = Textos.orquestador(error) }
    }

    /// `aceptando`: only from the box that showed what this same version asks for.
    func instalar(_ version: String, aceptando: Bool = false) async {
        guard tarea == nil else { return }
        tarea = .instalar
        defer { tarea = nil }
        falloPlugin = nil
        permisosRechazados = false
        var c: [String: Any] = ["version": version, "confirm": true]
        if aceptando { c["accept_capabilities"] = true }
        var dudoso = false
        do { try await pasarela.pedir(.pluginInstall, cuerpo: c) } catch { (falloPlugin, dudoso) = (Textos.orquestador(error), error.incierta) }
        await leerPlugin() // done or not, what counts is what the gateway says now
        if dudoso, plugin.fallo == nil, plugin.valor?.instalando == true || plugin.valor?.installed == version { falloPlugin = nil }
    }
}

extension Textos {
    static func orquestador(_ f: FalloPasarela) -> String {
        guard case .rechazado(_, let codigo) = f else { return f.texto }
        return switch codigo {
        case "install_in_progress": "Ya hay una instalación en marcha. Espera a que acabe."
        case "unknown_version": "Esa versión ya no está publicada. Pulsa «Comprobar ahora» y elige otra."
        case "cannot_install": "Desde aquí no se puede instalar. Mira «Instalar a mano»."
        case "audit_unavailable": "No se ha podido apuntar en el registro, así que no se ha cambiado nada. Prueba otra vez."
        case "orchestrator_offline", "orchestrator_unavailable": "OpenClaw no está conectado, así que no se puede mirar."
        default: f.texto
        }
    }

    /// Where an agent runs things.
    static func ejecuta(_ a: AgenteEjecuta) -> String {
        let donde = switch a.terminal {
        case "server": "Directamente en el servidor"
        case "sandbox": "En un espacio aparte"
        case "node": "En otro equipo"
        case "none": "Sin terminal"
        default: "No se sabe"
        }
        return a.files == "server" && a.terminal != "server" ? donde + ", pero abre archivos del servidor" : donde
    }

    static func ajusteAislamiento(_ clave: String) -> String {
        switch clave {
        case "tools.sessions.visibility": "Leer otras conversaciones"
        case "tools.agentToAgent.enabled": "Hablar con otros agentes"
        case "tools.elevated.enabled": "Salir de su espacio aparte"
        default: clave
        }
    }

    static func estadoAislamiento(_ a: Aislamiento.Ajuste) -> String {
        a.cerrado ? "Cerrado" : a.current == nil || a.current == .nada ? "Sin cerrar" : "Abierto"
    }

    /// The scopes OpenClaw granted, as a phrase: «leer, escribir y aprobar».
    static func permisosOpenClaw(_ scopes: [String]?) -> String? {
        let p = [("operator.read", "leer"), ("operator.write", "escribir"), ("operator.admin", "administrar")]
            .filter { scopes?.contains($0.0) == true }.map(\.1)
        return p.isEmpty ? nil : "Permisos: \(enumerar(p))"
    }

    static func instalacion(_ t: PluginFogar.Trabajo) -> String {
        if t.status == "installing" { return "Instalando la \(t.version)… OpenClaw tarda hasta un minuto." }
        if t.status == "done" { return "Instalada la \(t.version)." }
        let motivo = switch t.reason {
        case "download_failed": "No se pudo descargar. Prueba otra vez en un rato."
        case "too_large": "El paquete pesa más de lo permitido."
        case "checksum_mismatch": "El paquete no es el que se publicó, así que no se ha tocado nada."
        case "consent_required": "Pide permisos nuevos y hay que aceptarlos."
        case "install_failed": "OpenClaw no ha podido instalarla."
        case "install_timeout": "OpenClaw ha tardado demasiado."
        case "not_applied": "OpenClaw la ha guardado, pero sigue con la anterior hasta que se reinicie."
        default: "No se sabe por qué."
        }
        return "La \(t.version) no se ha instalado. \(motivo)"
    }

    static func pasosPlugin(_ v: String) -> String {
        let p = "fogarhome-openclaw-plugin-fogar-\(v).tgz"
        return """
        gh release download v\(v) -R fogarhome/fogar-openclaw -p \(p) -p SHA256SUMS
        sha256sum -c --ignore-missing SHA256SUMS
        openclaw plugins install npm-pack:./\(p) --force
        """
    }

    static func fecha(_ iso: String?) -> Date? {
        guard let iso else { return nil }
        return (try? Date(iso, strategy: .iso8601)) ?? (try? Date(iso, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }

    /// «hoy, 9:12», «ayer, 23:10», «20 de diciembre, 9:12».
    static func cuando(_ d: Date, ahora: Date = Date(), calendario: Calendar = .current) -> String {
        let es = Locale(identifier: "es_ES")
        var h = Date.FormatStyle(locale: es, calendar: calendario, timeZone: calendario.timeZone)
        h = h.hour().minute()
        let hora = d.formatted(h)
        if calendario.isDate(d, inSameDayAs: ahora) { return "hoy, \(hora)" }
        if let ayer = calendario.date(byAdding: .day, value: -1, to: ahora), calendario.isDate(d, inSameDayAs: ayer) { return "ayer, \(hora)" }
        return "\(dia(d, calendario: calendario)), \(hora)"
    }

    static func dia(_ d: Date, calendario: Calendar = .current) -> String {
        d.formatted(Date.FormatStyle(locale: Locale(identifier: "es_ES"), calendar: calendario, timeZone: calendario.timeZone).day().month(.wide))
    }
}
