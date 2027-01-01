import FogarWire
import Foundation
import Observation
import Testing
@testable import FogarDesktop

// The viewer and a reply being written (C9). The chat's own count, with a file open in the model,
// is the one it had before there was a viewer: 394 bodies for 60 tokens (`RepintadoChat`, main at
// 4125232). Nothing of the viewer changes with a token, so what reads it is not drawn.

#if DEBUG
@Suite(.serialized, .sinCompetir) struct RepintadoVisor {
    typealias Escena = RepintadoPorToken
    static let cuerposAntes = 394

    @Test(arguments: [false, true]) func unTrocitoNoLoToca(abierto: Bool) async throws {
        let b = try await CuerposPorPantalla.Banco(.chat)
        defer { b.cerrar() }
        let v = b.conv.visor
        if abierto {
            v.abrir([ArchivoVisible(id: "a", nombre: "a.txt", mime: "text/plain", bytes: 4) { _ in Data("hola".utf8) }], en: 0)
            #expect(await esperar { v.puedeGuardar })
        }
        var cambios = 0
        func mirar() {
            withObservationTracking { _ = (v.archivos.count, v.posicion, v.estado, v.aviso, v.guardando) } onChange: { MainActor.assumeIsolated { cambios += 1 } }
        }
        mirar()
        let tokens = CuerposPorPantalla.tokens
        let n = await b.contar(.chat, abierto ? "visor_abierto" : "visor_cerrado") {
            for (i, t) in Escena.trocear(RepintadoChat.hecha, en: tokens).enumerated() {
                b.link.recibir(Escena.parche(i + 1, t))
                await b.pintar()
            }
        }
        #expect(cambios == 0)
        let total = n.values.reduce(0, +)
        print("REPINTADO visor=\(abierto ? "abierto" : "cerrado") before=\(Self.cuerposAntes) after=\(total) tokens=\(tokens)")
        #expect(total <= Self.cuerposAntes * 11 / 10)
        // The tracking does see a change.
        v.abrir([ArchivoVisible(id: "b", nombre: "b.zip", mime: "application/zip", bytes: 4) { _ in Data() }], en: 0)
        #expect(cambios == 1)
    }

    /// A reply being written, with files in every other one: none of theirs is drawn again, and the
    /// rest costs what it did without them.
    @Test func niLosArchivosDeLasOtras() async throws {
        let b = try await CuerposPorPantalla.Banco(.chat)
        defer { b.cerrar() }
        let base = Escena.conversacion(reply: "").entries.map { e in
            guard case .turn(let t) = e, t.outcome != nil else { return e }
            return .turn(entrega(turno: t.turn_id, [deFogar("a-\(t.turn_id)", 0), deFogar("a-\(t.turn_id)", 1, "b.pdf"), deFogar(nil, nil, "c.png", error: "attachment_pending")], reply: t.reply))
        }
        let n0 = await b.contar(.chat, "con_archivos") {
            b.link.recibir(.conversation(vista(entradas: base, activity: .awaitingReply)))
            await b.pintar(.milliseconds(400))
        }
        #expect(n0["AdjuntoVisto", default: 0] > 0 && n0["GuardarTodos", default: 0] > 0, "they are there")
        let n = await b.contar(.chat, "archivos_de_otras") {
            for (i, t) in Escena.trocear(RepintadoChat.hecha, en: CuerposPorPantalla.tokens).enumerated() {
                b.link.recibir(Escena.parche(i + 1, t))
                await b.pintar()
            }
        }
        for v in ["ArchivosRespuesta", "AdjuntoVisto", "AbreArchivo", "GuardarTodos"] { #expect(n[v, default: 0] == 0, "\(v)") }
        let total = n.values.reduce(0, +)
        print("REPINTADO archivos before=\(Self.cuerposAntes) after=\(total)")
        #expect(n["RespuestaBloques", default: 0] >= CuerposPorPantalla.tokens * 9 / 10 && total <= Self.cuerposAntes * 11 / 10)
        // A file that comes draws its reply, not the others'.
        var luego = base
        if case .turn(let t)? = base.last(where: { if case .turn(let t) = $0 { t.outcome != nil } else { false } }), let i = base.lastIndex(of: .turn(t)) {
            luego[i] = .turn(entrega(turno: t.turn_id, Array(t.files.prefix(2)) + [deFogar("a-\(t.turn_id)", 2, "c.pdf")], reply: t.reply))
        }
        b.link.recibir(.conversation(vista(entradas: base, activity: .awaitingReply)))
        let una = await b.contar(.chat, "llega_uno") { b.link.recibir(.conversation(vista(entradas: luego, activity: .awaitingReply))) }
        #expect(una["ArchivosRespuesta"] == 1, "\(una)")
    }
}
#endif
