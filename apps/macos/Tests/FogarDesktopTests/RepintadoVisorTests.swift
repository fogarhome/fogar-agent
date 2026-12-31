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
}
#endif
