import FogarWire
import Foundation
import Testing
@testable import FogarDesktop

/// The gateway's `/system/state` as the app reads it (IPC v9, administrators), and what the
/// headline and the account block say about the services and the account.
@Suite struct EstadoSistemaLectura {
    /// The shape of the gateway's `_build_state`, with blocks the app does not use.
    static let completo = """
    {"gateway":{"started_at":"2026-12-04T10:00:00+00:00","uptime_s":11520.5,"version":"5.2.1","dashboards":1},
     "services":{"orchestrator":{"state":"RECONNECTING","last_error":"ConnectError","granted":["x"],"pairing":{}},
                 "stt":{"provider":"whisper","state":"CONNECTED","last_error":null},
                 "tts":{"provider":"piper","state":"DEGRADED","last_error":"timeout"}},
     "totals":{"sessions_active":3,"sessions_opened":41,"turns":{"normal":2,"push":0}},
     "sessions":[{"session_id":"s1","client_name":"Cocina","turn":null},{"client_name":"Salón"},{"client_name":""}],
     "home_assistant":{"connected":true,"ha_version":"2026.11.3","device":{"id":"h","name":"HA"}},
     "mdns":{"enabled":true},"tools":{"status":"ok"}}
    """

    @Test func readsWhatTheDashboardShows() throws {
        let e = try #require(EstadoSistema.leer(Self.completo))
        #expect(e.gateway?.version == "5.2.1")
        #expect(e.gateway?.uptime_s == 11520.5)
        #expect(e.services?.orchestrator?.estado == .reconnecting)
        #expect(e.services?.orchestrator?.last_error == "ConnectError")
        #expect(e.services?.stt?.estado == .up)
        #expect(e.services?.stt?.provider == "whisper")
        #expect(e.services?.tts?.estado == .down) // DEGRADED is down, like the agent's mapping
        #expect(e.home_assistant?.connected == true)
        #expect(e.home_assistant?.ha_version == "2026.11.3")
        #expect(e.sesionesActivas == 3)
        #expect(e.sessions?.map(\.nombre).sorted() == ["Cocina", "Salón", "Sin nombre"])
    }

    /// A gateway without some blocks (no session list for a reader without that permission, no
    /// Home Assistant) still shows what it sent.
    @Test func missingBlocksAreJustMissing() throws {
        let e = try #require(EstadoSistema.leer(#"{"gateway":{"version":"5.0.0"},"sessions":[{"client_name":"Mac"}]}"#))
        #expect(e.gateway?.version == "5.0.0")
        #expect(e.services == nil)
        #expect(e.home_assistant == nil)
        #expect(e.sesionesActivas == 1) // no count: the list's length
        let vacio = try #require(EstadoSistema.leer("{}"))
        #expect(vacio.gateway == nil)
    }

    @Test func anUnknownServiceStateIsUnknown() throws {
        let e = try #require(EstadoSistema.leer(#"{"services":{"stt":{"state":"STARTING"},"tts":{}}}"#))
        #expect(e.services?.stt?.estado == .unknown)
        #expect(e.services?.tts?.estado == .unknown)
    }

    @Test func notAnObjectIsNothing() {
        #expect(EstadoSistema.leer("") == nil)
        #expect(EstadoSistema.leer("[]") == nil)
        #expect(EstadoSistema.leer("not json") == nil)
    }
}

@Suite struct TextosDeServicios {
    static func status(tts: WireService = .up, transcriber: WireService = .up, orchestrator: WireService = .up,
                       account: WireAccount? = nil, phase: WirePhase = .ready) -> WireStatus {
        WireStatus(link: "ready", phase: phase,
                   gateway: WireGateway(address: "https://green-house.ts.net", name: "green-house", version: "5.2.1", client_name: "Mac", user: "sito"),
                   sessions: 1, turns_completed: 0, boot_mode: "normal", peer_check: .sameSigner,
                   transcriber: transcriber, tts: tts, read_only: false, account: account, orchestrator: orchestrator, outages: [])
    }

    static let admin = WireAccount(display_name: "Sito", username: "sito", role: "owner", home: "Casa de Sito", admin: true, permissions: [])
    static let miembro = WireAccount(display_name: "Ana", username: "ana", role: "member", home: "Casa de Sito", admin: false, permissions: [])

    /// The agent starting again is not «you are not the owner».
    @Test func sinCuentaNoSeSabeSiEsDueno() {
        #expect(AgentLink.esDueno(.live(Self.status(account: Self.admin))) == true)
        #expect(AgentLink.esDueno(.live(Self.status(account: Self.miembro))) == false)
        #expect(AgentLink.esDueno(.live(Self.status())) == nil && AgentLink.esDueno(.notRunning) == nil && AgentLink.esDueno(.looking) == nil)
    }

    @Test func allUpIsJustConnected() {
        let t = Textos.titular(.live(Self.status()))
        #expect(t.titulo == "Conectado a green-house")
        #expect(t.tono == .ok)
    }

    @Test func theHeadlineSaysWhichServiceIsDown() {
        let t = Textos.titular(.live(Self.status(tts: .down)))
        #expect(t.titulo == "Conectado, pero la voz no responde")
        #expect(t.tono == .warn)
        #expect(Textos.titular(.live(Self.status(transcriber: .reconnecting))).titulo == "Conectado, pero la transcripción no responde")
        #expect(Textos.titular(.live(Self.status(tts: .down, transcriber: .down))).titulo
                == "Conectado, pero la transcripción y la voz no responden")
    }

    /// OpenClaw only counts for an administrator (the agent only knows it while one watches).
    @Test func openClawOnlyForAnAdministrator() {
        #expect(Textos.titular(.live(Self.status(orchestrator: .down, account: Self.miembro))).titulo == "Conectado a green-house")
        #expect(Textos.titular(.live(Self.status(orchestrator: .down, account: Self.admin))).titulo
                == "Conectado, pero OpenClaw no responde")
        #expect(Textos.servicios(Self.status(account: Self.miembro)).map(\.nombre) == ["Transcripción", "Voz"])
        #expect(Textos.servicios(Self.status(account: Self.admin)).map(\.nombre) == ["OpenClaw", "Transcripción", "Voz"])
    }

    /// An unknown service is shown on its node only; a degraded one also warns in the headline,
    /// like its node, and a down one outranks it.
    @Test func degradedWarnsAndUnknownDoesNot() {
        #expect(Textos.titular(.live(Self.status(transcriber: .unknown))).titulo == "Conectado a green-house")
        let t = Textos.titular(.live(Self.status(tts: .degraded)))
        #expect(t.titulo == "Conectado, pero la voz va con problemas" && t.tono == .warn)
        #expect(Textos.titular(.live(Self.status(tts: .degraded, transcriber: .degraded))).titulo
                == "Conectado, pero la transcripción y la voz van con problemas")
        #expect(Textos.titular(.live(Self.status(tts: .degraded, transcriber: .down))).titulo
                == "Conectado, pero la transcripción no responde")
    }

    @Test func theAccountBlockSaysWhoWhereAndTheRole() {
        let s = Self.status(account: Self.admin)
        #expect(Textos.nombreCuenta(s) == "Sito")
        #expect(Textos.detalleCuenta(s) == "Casa de Sito · Dueño")
        #expect(Textos.rol("admin") == "Administrador")
        #expect(Textos.rol("member") == "Miembro")
        #expect(Textos.rol("guest") == "guest")
        // Before `/auth/me` answers: the gateway's user and name.
        let sinCuenta = Self.status()
        #expect(Textos.nombreCuenta(sinCuenta) == "sito")
        #expect(Textos.detalleCuenta(sinCuenta) == "green-house")
    }

    @Test func enumeratesInSpanish() {
        #expect(Textos.enumerar(["la voz"]) == "la voz")
        #expect(Textos.enumerar(["a", "b", "c"]) == "a, b y c")
        #expect(Textos.enumerar([]) == "")
    }
}
