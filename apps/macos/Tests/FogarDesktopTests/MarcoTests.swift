import AppKit
import SwiftUI
import Testing
@testable import FogarDesktop

@Suite struct MarcoTests {
    private func luz(_ c: Color, _ tema: NSAppearance.Name) -> Double {
        var l = 0.0
        NSAppearance(named: tema)!.performAsCurrentDrawingAppearance {
            let n = NSColor(c).usingColorSpace(.sRGB)!
            let v = [n.redComponent, n.greenComponent, n.blueComponent].map { x -> Double in
                let x = Double(x); return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
            }
            l = 0.2126 * v[0] + 0.7152 * v[1] + 0.0722 * v[2]
        }
        return l
    }

    private func contraste(_ x: Color, _ y: Color, _ tema: NSAppearance.Name) -> Double {
        let (a, b) = (luz(x, tema), luz(y, tema))
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    /// WCAG 1.4.3, also where the room is brightest: text sits straight on it.
    @Test func elTextoSeLeeSobreElVerde() {
        for tema in [NSAppearance.Name.darkAqua, .aqua] {
            for texto in [Color.hueso, .huesoSuave, .huesoTenue, .error, .enlace, .degradado] {
                for fondo in [Color.salaAlta, .salaMedia, .salaBaja, .columna, .noche] {
                    #expect(contraste(texto, fondo, tema) >= 4.5)
                }
            }
            // WCAG 1.4.11: the outline that identifies a control.
            #expect(contraste(.bordeControl, .salaMedia, tema) >= 3)
            #expect(contraste(.bordeControl, .salaAlta, tema) >= 3)
            for texto in [Color.hueso, .huesoSuave, .huesoTenue, .enlace] {
                #expect(contraste(texto, .burbuja, tema) >= 4.5)
            }
        }
    }

    @Test func laColumnaSeRecuerda() {
        let antes = UserDefaults.standard.object(forKey: "columnaChats")
        defer { UserDefaults.standard.set(antes, forKey: "columnaChats") }
        UserDefaults.standard.removeObject(forKey: "columnaChats")
        let nav = Navegacion()
        #expect(nav.columna)
        nav.columna = false
        #expect(!Navegacion().columna)
    }

    @Test func laTiraDiceLoQueEspera() {
        #expect(TiraPrincipal.leido(.conversacion, permisos: 0, estado: .init(state: .looking)) == "Chats")
        #expect(TiraPrincipal.leido(.conversacion, permisos: 2, estado: .init(state: .looking)) == "Chats, 2 permisos pendientes")
        #expect(TiraPrincipal.leido(.ajustes, permisos: 2, estado: .init(state: .notRunning)) == "Ajustes. Agente parado")
        #expect(TiraPrincipal.leido(.ajustes, permisos: 0, estado: .init(state: .looking)) == "Ajustes")
    }

    @Test func ajustesEnseñaLoQueLaCuentaPuede() {
        let deCasa = ApartadoAjustes.visibles { ["house.view", "chat"].contains($0) }
        #expect(!deCasa.contains { $0.grupo == .fogar })
        #expect(deCasa.count == 7)
        #expect(ApartadoAjustes.visibles { $0 == "people" }.filter { $0.grupo == .fogar } == [.personas])
        #expect(ApartadoAjustes.visibles { _ in true } == ApartadoAjustes.allCases)
    }

    @Test func elGatewayDiceQueFallo() {
        #expect(Pasarela.codigo(Data(#"{"detail":"last_owner"}"#.utf8)) == "last_owner")
        #expect(Pasarela.codigo(Data(#"{"detail":{"code":"ha_unavailable"}}"#.utf8)) == "ha_unavailable")
        #expect(Pasarela.codigo(Data(#"{"detail":[{"loc":["body"]}]}"#.utf8)) == nil)
        #expect(Pasarela.codigo(Data()) == nil)
    }
}
