import AppKit
import FogarWire
import Foundation
import SwiftUI
import Testing
@testable import FogarDesktop

// How many times each view's `body` really runs, with the app's own views mounted in a window off
// the screen (never ordered in) over a live link: while a reply is streamed, when it ends, and on
// each push that is not the conversation's. Printed as `CUERPOS …`, one line per view, so two
// builds can be compared.

#if DEBUG
nonisolated enum Pantalla: String, CaseIterable, Sendable {
    case tira, chat, actividad, conexion, sesiones, casa, ajustes, menu
}

@Suite(.serialized, .sinCompetir) struct CuerposPorPantalla {
    typealias Escena = RepintadoPorToken
    static let tokens = 60

    nonisolated static let estado = WireStatus(
        link: "ready", phase: .ready,
        gateway: WireGateway(address: "https://casa.example", name: "casa", version: "5.37.0", client_name: "Mac", user: "ana"),
        sessions: 3, turns_completed: 2, boot_mode: "normal", peer_check: .sameSigner, transcriber: .up, tts: .up, read_only: false,
        account: WireAccount(display_name: "Ana", username: "ana", role: "owner", home: "Casa de Ana", admin: true,
                             permissions: ["house.view", "house.control", "chat", "chat.approve", "people", "devices", "status", "settings"]),
        orchestrator: .up, outages: [])

    nonisolated static func sistema(_ uptime: Int, sesiones: Int = 2) -> WireResponse {
        .systemState(WireSystemState(json: """
        {"gateway":{"started_at":"2026-12-04T10:00:00+00:00","uptime_s":\(uptime),"version":"5.37.0"},
         "services":{"orchestrator":{"state":"CONNECTED"},"stt":{"provider":"whisper","state":"CONNECTED"},"tts":{"provider":"piper","state":"CONNECTED"}},
         "totals":{"sessions_active":\(sesiones),"sessions_opened":41},
         "sessions":[{"session_id":"s1","client_id":"d-1","client_name":"\(sesiones == 2 ? "Cocina" : "Despacho")","age_s":300,"turn":{"kind":"idle","since_s":0},"turn_count":3},
                     {"session_id":"s2","client_id":"d-2","client_name":"Salón","age_s":90,"turn":{"kind":"idle","since_s":0},"turn_count":1}],
         "home_assistant":{"connected":true,"ha_version":"2026.12.1"}}
        """, error: nil))
    }

    /// Two and a half minutes ago: the pictures of two builds say the same.
    nonisolated static let desde = Int(Date.now.timeIntervalSince1970 * 1000) - 150_000

    nonisolated static func corre(_ pasos: Int) -> WireResponse {
        .activity(WireRunningTurns(turns: ["c1", "c2"].map { c in
            WireRunningTurn(conversation: c, turn_id: "t-\(c)", since_ms: desde, progress: .tool, tool: "exec",
                            steps: (1...(c == "c1" ? pasos : 2)).map {
                                WireStep(step: UInt32($0), name: "exec", state: .done, ms: 120, detail: nil, at: 0, io: false)
                            }, steps_left_out: 0)
        }))
    }

    nonisolated static let sesiones = #"{"sessions":["# + (1...20).map {
        #"{"session_id":"s\#($0)","client_id":"d-\#($0 % 3)","status":"\#($0 < 6 ? "active" : "completed")","started_at":"2026-12-04T10:\#($0 + 10):00+00:00","turn_count":\#($0)}"#
    }.joined(separator: ",") + "]}"

    nonisolated static func permiso(_ id: String, _ chat: String, _ kind: WireApprovalKind = .exec) -> WireApproval {
        WireApproval(id: id, conversation: chat, kind: kind, title: "Mirar el disco", summary: "df -h /", risk: .normal,
                     expires_at: nil, resolved: nil, cut: false)
    }

    /// Steps of every kind in a reply under way, and two messages waiting: what a chat may show at once.
    static func llena() -> WireConversation {
        let texto = "He mirado la casa.\n\nAhora sigo con el disco."
        func paso(_ n: UInt32, _ e: WireStepState, _ detalle: String?, at: UInt32) -> WireStep {
            WireStep(step: n, name: "exec", state: e, ms: e == .running ? nil : 120 * n, detail: detalle, at: at, io: n % 2 == 0)
        }
        let pasos = (1...5).map { paso($0, .done, "ls \($0)", at: 0) } + [paso(6, .failed, "cat nada", at: 18), paso(7, .running, "df -h /", at: 18)]
        return vista(entradas: Escena.historia() + [
            .turn(WireTurn(turn_id: "t19", source: .mine, by_name: nil, by_self: true, reply: texto, progress: .tool, tool: "exec",
                           outcome: nil, error_code: nil, history_id: nil, steps: pasos)),
            .message(mensaje("¿Y la luz del pasillo?", .pending)), .message(mensaje("Apaga la tele", .pending, mio: false, de: "Eva"))],
                     activity: .awaitingReply)
    }

    /// Everything a screen reads, live over a socket.
    @MainActor final class Banco {
        let agente: FakeAgent
        let enlace: AgentLink
        let link: ConversationLink
        let conv: Conversacion
        let nav: Navegacion
        let casa = Banco.casa()
        private let apartado = UserDefaults.standard.string(forKey: "apartadoAjustes")
        let ventana: NSWindow
        private(set) var tamano = CGSize(width: 1100, height: 740)

        /// `entera`: the whole window, with its strip and what goes over it. `archivos`: what the
        /// gateway says of the file `message/index`.
        init(_ p: Pantalla, esquema: ColorScheme = .dark, tamano medida: CGSize? = nil, entera: Bool = false,
             archivos: (@Sendable (String?) -> [WireResponse])? = nil) async throws {
            // Always the same page, whatever another test left kept; put back in `cerrar`.
            UserDefaults.standard.set("conexion", forKey: "apartadoAjustes")
            nav = Navegacion()
            nav.columna = true
            let base = Escena.conversacion(reply: "")
            let lista = (1...30).map { resumen("c\($0)", "Conversación \($0)", enMarcha: $0 < 3) }
            let responde = agenteConversacion(Registro(), inicial: base, lista: lista)
            agente = try FakeAgent { req in
                switch req {
                case .status: [.status(CuerposPorPantalla.estado)]
                case .subscribe: [.subscribed, .event(CuerposPorPantalla.estado)]
                case .watchSystemState(let w): [.systemStateWatch(w)] + (w.on ? [CuerposPorPantalla.sistema(1000)] : [])
                case .watchActivity(let w): [.activityWatch(w)] + (w.on ? [CuerposPorPantalla.corre(2)] : [])
                case .watchApprovals: [.approvalsSubscribed, .approvals(WireApprovals(items: [], can_approve_high: true))]
                case .watchAlerts: [.alertsSubscribed, .alerts(WireAlerts(alerts: [])), .automations(WireAutomations(automations: []))]
                case .gatewayCall(let g) where g.op == .sessions: [.gatewayPart(WireGatewayPart(status: 200, text: CuerposPorPantalla.sesiones, last: true))]
                case .gatewayCall(let g) where g.op == .messageFile: archivos?(g.sub) ?? responde(req)
                default: responde(req)
                }
            }
            (link, conv) = try await conectar(agente)
            enlace = AgentLink(socketPath: agente.path, verificacion: .rutaYUsuario)
            enlace.start()
            let vista = if entera { AnyView(RootView()) } else { switch p {
            case .tira: AnyView(TiraPrincipal())
            case .chat: AnyView(ConversacionView())
            case .actividad: AnyView(ActividadView())
            case .conexion: AnyView(AjustesConexion())
            case .sesiones: AnyView(PaginaSesiones(nombres: nil, volver: {}).modifier(VigilaCasa(rechazo: .constant(nil))))
            case .casa: AnyView(InicioCasa(verTodos: {}).environment(casa))
            case .ajustes: AnyView(AjustesView())
            case .menu: AnyView(MenuBarView())
            } }
            if entera { nav.saltar(.init(seccion: .conversacion, apartado: nil, luego: {})) }
            if p == .menu { tamano = CGSize(width: 340, height: 600) }
            if let medida { tamano = medida }
            ventana = NSWindow(contentRect: .init(origin: .init(x: -10_000, y: -10_000), size: tamano), styleMask: [.borderless],
                               backing: .buffered, defer: false)
            ventana.isReleasedWhenClosed = false
            let raiz = NSHostingView(rootView: vista
                .environment(enlace).environment(conv).environment(Vocabulario(link: link)).environment(nav)
                .environment(ServicioAgente()).environment(Bandeja(link: link)).environment(Avisos(link: link, enPantalla: false))
                .environment(DictadoSistema())
                .environment(\.ventanaVisible, true)
                .environment(\.colorScheme, esquema)
                .frame(width: tamano.width, height: tamano.height)
                .background(Color.noche))
            raiz.sizingOptions = []
            ventana.contentView = raiz
            ventana.appearance = NSAppearance(named: esquema == .dark ? .darkAqua : .aqua)
            let (l, e) = (link, enlace)
            #expect(await esperar {
                l.lista.count == 30 && e.state.status != nil && l.vista == base && l.permisos != nil && l.alertas != nil
                    && l.automatizaciones != nil && (p != .actividad || l.enMarcha != nil)
                    && (![.conexion, .sesiones, .ajustes].contains(p) || l.casa != nil)
            })
            // What each screen asked for on appearing, and the animations of its arrival.
            await pintar(.milliseconds(1200))
            link.recibir(.conversation(base)) // The patches are numbered from here.
            await pintar(.milliseconds(300))
        }

        static func casa() -> Casa {
            let c = Casa()
            let luces = (1...12).map { Entidad(id: "light.l\($0)", nombre: "Luz \($0)", clase: nil, area: "a\($0 % 4)", estado: $0 % 2 == 0 ? "on" : "off") }
            c.recibir(.foto(FotoCasa(areas: (0..<4).map { Area(area_id: "a\($0)", name: "Sala \($0)", floor_id: nil) }, entidades: luces)))
            return c
        }

        /// Lets the pending changes be drawn.
        func pintar(_ d: Duration = .milliseconds(12)) async {
            ventana.contentView?.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: d)
            ventana.contentView?.layoutSubtreeIfNeeded()
        }

        /// The bodies that ran while `hace` did, printed.
        func contar(_ p: Pantalla, _ suceso: String, _ hace: () async -> Void) async -> [String: Int] {
            await pintar(.milliseconds(200))
            CuentaCuerpos.vaciar()
            await hace()
            await pintar(.milliseconds(60))
            let n = CuentaCuerpos.n
            print("CUERPOS screen=\(p.rawValue) event=\(suceso) total=\(n.values.reduce(0, +))")
            for (v, k) in n.sorted(by: { $0.key < $1.key }) { print("CUERPOS screen=\(p.rawValue) event=\(suceso) view=\(v) n=\(k)") }
            return n
        }

        func foto() throws -> Data {
            let v = try #require(ventana.contentView)
            v.layoutSubtreeIfNeeded()
            let mapa = try #require(v.bitmapImageRepForCachingDisplay(in: v.bounds))
            v.cacheDisplay(in: v.bounds, to: mapa)
            return try #require(mapa.representation(using: .png, properties: [:]))
        }

        func cerrar() {
            link.stop()
            enlace.stop()
            ventana.contentView = nil
            UserDefaults.standard.set(apartado, forKey: "apartadoAjustes")
        }
    }

    @Test(arguments: Pantalla.allCases) func cuerposDeCadaPantalla(_ p: Pantalla) async throws {
        let b = try await Banco(p)
        defer { b.cerrar() }
        let trozos = Escena.trocear(String(Escena.respuesta().prefix(1200)), en: Self.tokens)

        _ = await b.contar(p, "quieto") { try? await Task.sleep(for: .seconds(1)) }
        let n = await b.contar(p, "trocitos") {
            for (i, t) in trozos.enumerated() {
                b.link.recibir(Escena.parche(i + 1, t))
                await b.pintar()
            }
        }
        // The bench draws what a token changes: the growing row runs once for each.
        if p == .chat { #expect(n["RespuestaBloques", default: 0] >= Self.tokens * 9 / 10) }
        let hecha = trozos.joined()
        _ = await b.contar(p, "fin_de_turno") {
            b.link.recibir(.conversation(vista(entradas: Escena.historia() + [.turn(Escena.turnoDe(
                "t19", reply: hecha, acabado: true, pasos: [Escena.paso(1, at: 0)]))])))
        }
        _ = await b.contar(p, "sistema_igual") {
            for i in 1...10 { b.link.recibir(Self.sistema(1000 + i * 5)); await b.pintar() }
        }
        let anda = await b.contar(p, "actividad") {
            for i in 3...12 { b.link.recibir(Self.corre(i)); await b.pintar() }
        }
        _ = await b.contar(p, "actividad_igual") {
            for _ in 1...10 { b.link.recibir(Self.corre(12)); await b.pintar() }
        }
        let luz = await b.contar(p, "luz") {
            for i in 1...10 { b.casa.recibir(.cambio(id: "light.l1", estado: i % 2 == 0 ? "off" : "on", cuando: nil, atr: Atributos())); await b.pintar() }
        }
        // No zero counts for a screen that is not alive: each one follows what is its own.
        let suyo = await b.contar(p, "suyo") {
            b.link.recibir(Self.sistema(1000, sesiones: 5))
            b.link.recibir(.approvals(WireApprovals(items: [Self.permiso("p1", "c1")], can_approve_high: true)))
            b.link.recibir(.conversations(WireConversations(conversations: [resumen("c1", "Otro nombre")], state: .ready)))
            await b.pintar(.milliseconds(200))
        }
        switch p {
        case .actividad: #expect(anda["FilaTrabajo", default: 0] >= 10)
        case .casa: #expect(luz.values.reduce(0, +) >= 10)
        case .sesiones: #expect(suyo["FilaGuardada", default: 0] > 0)
        case .tira, .chat, .conexion, .ajustes, .menu: #expect(!suyo.isEmpty)
        }
    }

    /// The pictures of each screen, light and dark, to compare two builds. Only when asked for.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FOGAR_FOTOS"] != nil), arguments: Pantalla.allCases, [true, false])
    func fotos(_ p: Pantalla, _ oscuro: Bool) async throws {
        let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["FOGAR_FOTOS"] ?? "")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Tipo.registrar()
        let b = try await Banco(p, esquema: oscuro ? .dark : .light)
        defer { b.cerrar() }
        func guardar(_ momento: String) throws {
            try b.foto().write(to: dir.appending(path: "\(p.rawValue)-\(oscuro ? "oscuro" : "claro")-\(momento).png"))
        }
        try guardar("empieza")
        b.link.recibir(Escena.parche(1, String(Escena.respuesta().prefix(900))))
        await b.pintar(.milliseconds(700))
        try guardar("escribe")
        b.link.recibir(.conversation(vista(entradas: Escena.historia() + [.turn(Escena.turnoDe(
            "t19", reply: String(Escena.respuesta().prefix(900)), acabado: true, pasos: [Escena.paso(1, at: 0)]))])))
        await b.pintar(.milliseconds(900))
        try guardar("acaba")
        guard p == .chat || p == .actividad else { return }
        b.link.recibir(.conversation(Self.llena()))
        await b.pintar(.milliseconds(900))
        try guardar("pasos-y-cola")
        b.link.recibir(.approvals(WireApprovals(items: [Self.permiso("p1", "c1"), Self.permiso("p2", "c1", .plugin)], can_approve_high: true)))
        await b.pintar(.milliseconds(900))
        try guardar("permiso")
        b.link.recibir(.approvals(WireApprovals(items: [], can_approve_high: true)))
        b.link.recibir(.conversation(vista(id: nil)))
        await b.pintar(.milliseconds(1500))
        try guardar("nuevo")
        b.link.stop()
        await b.pintar(.milliseconds(900))
        try guardar("sin-conexion")
    }
}
#endif
