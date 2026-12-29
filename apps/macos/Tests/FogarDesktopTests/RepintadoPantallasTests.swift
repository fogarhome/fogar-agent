import FogarWire
import Foundation
import Testing
@testable import FogarDesktop

// The screens beside the chat: a token of the reply runs no `body` of theirs, and each still
// follows what it shows. On the bench of `CuerposPorPantalla`.

#if DEBUG
@Suite(.serialized, .sinCompetir) struct RepintadoPantallas {
    typealias Banco = CuerposPorPantalla.Banco
    typealias Escena = RepintadoPorToken

    @Test(arguments: [Pantalla.conexion, .ajustes, .actividad, .sesiones, .casa, .menu, .tira])
    func unTrocitoNoLasToca(_ p: Pantalla) async throws {
        let b = try await Banco(p)
        defer { b.cerrar() }
        let n = await b.llegan(p)
        #expect(n.isEmpty, "\(n)")
    }

    @Test func elMicroCambiaDePermiso() async throws {
        let b = try await Banco(.conexion)
        defer { b.cerrar() }
        let n = await b.llega(.conexion, "micro", .conversation(vista(entradas: Escena.conversacion(reply: "").entries,
                                                                     activity: .awaitingReply, mic: .denied)))
        #expect(n["EsteMac", default: 0] > 0)
    }

    /// The bench's state (`CuerposPorPantalla.sistema`), with the first session's name and age.
    static func sistema(_ uptime: Int = 1000, nombre: String = "Cocina", edad: Int = 300) -> WireResponse {
        .systemState(WireSystemState(json: """
        {"gateway":{"started_at":"2026-12-04T10:00:00+00:00","uptime_s":\(uptime),"version":"5.37.0"},
         "services":{"orchestrator":{"state":"CONNECTED"},"stt":{"provider":"whisper","state":"CONNECTED"},"tts":{"provider":"piper","state":"CONNECTED"}},
         "totals":{"sessions_active":2,"sessions_opened":41},
         "sessions":[{"session_id":"s1","client_id":"d-1","client_name":"\(nombre)","age_s":\(edad),"turn":{"kind":"idle","since_s":0},"turn_count":3},
                     {"session_id":"s2","client_id":"d-2","client_name":"Salón","age_s":90,"turn":{"kind":"idle","since_s":0},"turn_count":1}],
         "home_assistant":{"connected":true,"ha_version":"2026.12.1"}}
        """, error: nil))
    }

    @Test func conexionSigueSusSesiones() async throws {
        let b = try await Banco(.conexion)
        defer { b.cerrar() }

        var n = await b.llega(.conexion, "nombre", Self.sistema(nombre: "Despacho"))
        #expect(n["FilaSesion", default: 0] > 0)
        #expect(n["CeldaConectado", default: 0] > 0)

        n = await b.llega(.conexion, "edad", Self.sistema(nombre: "Despacho", edad: 900))
        #expect(n["FilaSesion", default: 0] > 0, "how long it has been connected")

        // Only the gateway's own time: its cell counts it, no session runs again.
        n = await b.llega(.conexion, "encendido", Self.sistema(9000, nombre: "Despacho", edad: 900))
        #expect(n["DesdeQueSeEncendio", default: 0] > 0)
        #expect(n["FilaSesion", default: 0] == 0)
        #expect(n["CeldaConectado", default: 0] == 0)

        n = await b.llega(.conexion, "igual", Self.sistema(9000, nombre: "Despacho", edad: 900))
        #expect(n.isEmpty, "\(n)")
    }

    @Test func sesionesSigueLosNombres() async throws {
        let b = try await Banco(.sesiones)
        defer { b.cerrar() }
        let n = await b.llega(.sesiones, "nombre", Self.sistema(nombre: "Despacho"))
        #expect(n["FilaGuardada", default: 0] > 0)
    }

    @Test func unPasoSoloTocaSuTrabajo() async throws {
        let b = try await Banco(.actividad)
        defer { b.cerrar() }
        let n = await b.contar(.actividad, "pasos") {
            for i in 3...7 {
                b.link.recibir(CuerposPorPantalla.corre(i))
                await b.pintar()
            }
        }
        #expect(n["DetalleTrabajo", default: 0] > 0, "its steps are on show")
        // One row of the two for each push, and nothing of it that a step does not change.
        #expect((1...5).contains(n["FilaTrabajo", default: 0]))
        for v in ["PieTrabajo", "TituloTrabajo", "ResumenActividad", "SelloTrabajo", "CadaMinuto", "Empezo"] {
            #expect(n[v, default: 0] == 0, "\(v) ran for a step")
        }
    }

    static func corren(_ chats: [String]) -> WireResponse {
        .activity(WireRunningTurns(turns: chats.map {
            WireRunningTurn(conversation: $0, turn_id: "t-\($0)", since_ms: CuerposPorPantalla.desde, progress: .tool, tool: "exec",
                            steps: [], steps_left_out: 0)
        }))
    }

    @Test func unTrabajoEmpiezaYOtroAcaba() async throws {
        let b = try await Banco(.actividad)
        defer { b.cerrar() }

        var n = await b.llega(.actividad, "empieza", Self.corren(["c1", "c2", "c3"]))
        #expect(n["ResumenActividad", default: 0] > 0, "three under way")
        #expect(n["TituloTrabajo", default: 0] > 0, "the new one has its row")
        #expect(n["PieTrabajo", default: 0] > 0)

        // The one on show ends: the next takes its place.
        n = await b.llega(.actividad, "acaba", Self.corren(["c2", "c3"]))
        #expect(n["ResumenActividad", default: 0] > 0, "two under way")
        #expect(n["DetalleTrabajo", default: 0] > 0)
        #expect(n["Empezo", default: 0] > 0)
    }
}
#endif
