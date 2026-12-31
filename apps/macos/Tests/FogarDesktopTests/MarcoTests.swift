import AppKit
import SwiftUI
import Testing
@testable import FogarDesktop

@Suite struct MarcoTests {
    /// `sobre`: what is seen through a veil.
    private func luz(_ c: Color, _ tema: NSAppearance.Name, sobre fondo: Color? = nil) -> Double {
        var l = 0.0
        NSAppearance(named: tema)!.performAsCurrentDrawingAppearance {
            let n = NSColor(c).usingColorSpace(.sRGB)!, f = NSColor(fondo ?? c).usingColorSpace(.sRGB)!, a = fondo == nil ? 1 : n.alphaComponent
            let v = [(n.redComponent, f.redComponent), (n.greenComponent, f.greenComponent), (n.blueComponent, f.blueComponent)].map { x, y -> Double in
                let x = Double(x * a + y * (1 - a)); return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
            }
            l = 0.2126 * v[0] + 0.7152 * v[1] + 0.0722 * v[2]
        }
        return l
    }

    private func contraste(_ x: Color, _ y: Color, _ tema: NSAppearance.Name) -> Double {
        contraste(luz(x, tema), luz(y, tema))
    }

    private func contraste(_ a: Double, _ b: Double) -> Double {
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

    /// The outline of the file that is open, on its own row, pointed at too. (With Increase Contrast,
    /// 3.8:1 at least, worked out by hand: macOS does not give that appearance to a test.)
    @Test func elArchivoAbiertoSeDistingue() {
        for tema in [NSAppearance.Name.darkAqua, .aqua] {
            for fondo in [Color.burbuja, .salaAlta, .salaMedia, .columna] {
                for velo in [Color.velo, .veloAlto] {
                    #expect(contraste(luz(.archivoAbierto, tema), luz(velo, tema, sobre: fondo)) >= 3)
                }
            }
            // The permissions and the notices, over an image.
            #expect(contraste(.bordeControl, .noche, tema) >= 3)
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

    @Test func cerrarLaAppPreguntaPorLoSinGuardar() {
        let nav = Navegacion(), pagina = UUID(), antes = nav.seccion
        var cierra = 0
        #expect(nav.salir { cierra += 1 } && nav.salto == nil)
        nav.declarar(pagina, sinGuardar: true)
        #expect(!nav.salir { cierra += 1 } && nav.salto != nil && cierra == 0)
        nav.quedarse()
        #expect(nav.salto == nil && cierra == 0)
        // Confirmed, it goes, and nothing asks again.
        #expect(!nav.salir { cierra += 1 })
        if let s = nav.salto { nav.saltar(s) }
        #expect(cierra == 1 && nav.seccion == antes && nav.salir {})
        // Saved meanwhile, it goes by itself.
        nav.declarar(pagina, sinGuardar: true)
        #expect(!nav.salir { cierra += 1 })
        nav.declarar(pagina, sinGuardar: false)
        #expect(cierra == 2)
    }

    @Test func unSaltoNoPierdeLoSinGuardar() {
        let claves = ["seccion", "apartadoAjustes"], antes = claves.map { UserDefaults.standard.object(forKey: $0) }
        defer { for (k, v) in zip(claves, antes) { UserDefaults.standard.set(v, forKey: k) } }
        let nav = Navegacion(), pagina = UUID(), otra = UUID()
        var abierto = 0
        nav.ir(.ajustes, .voz)
        #expect(nav.seccion == .ajustes && nav.apartado == .voz && nav.salto == nil)

        nav.declarar(pagina, sinGuardar: true)
        nav.ir(.ajustes) // where it already is
        #expect(nav.salto == nil)
        nav.ir(.conversacion) { abierto += 1 }
        #expect(nav.seccion == .ajustes && nav.salto != nil && abierto == 0)
        nav.quedarse()
        #expect(nav.seccion == .ajustes && nav.salto == nil && abierto == 0)
        nav.abrirAjustes(.hora)
        #expect(nav.apartado == .voz && nav.salto?.apartado == .hora)

        // The last one asked is the one that waits; confirmed, it goes with what came after it.
        nav.ir(.conversacion) { abierto += 1 }
        if let s = nav.salto { nav.saltar(s) }
        #expect(nav.seccion == .conversacion && nav.apartado == .voz && nav.salto == nil && abierto == 1)
        nav.declarar(pagina, sinGuardar: false) // the page that goes
        #expect(abierto == 1)

        // A new page appears before the old one goes; saved meanwhile, the jump goes by itself.
        nav.ir(.ajustes, .personas)
        nav.declarar(pagina, sinGuardar: true)
        nav.declarar(otra, sinGuardar: true, cambiaClave: true)
        #expect(nav.cambiaClave)
        nav.declarar(pagina, sinGuardar: false)
        nav.ir(.casa)
        #expect(nav.seccion == .ajustes)
        nav.declarar(otra, sinGuardar: false)
        #expect(nav.seccion == .casa)
    }

    @Test func laSesionRetiradaNoPregunta() {
        let antes = UserDefaults.standard.object(forKey: "seccion")
        defer { UserDefaults.standard.set(antes, forKey: "seccion") }
        let nav = Navegacion()
        nav.ir(.ajustes)
        nav.declarar(UUID(), sinGuardar: true)
        nav.ir(.casa)
        nav.saltar(.init(seccion: .iniciarSesion, apartado: nil, luego: {}))
        #expect(nav.seccion == .iniciarSesion && nav.salto == nil)
        nav.ir(.conversacion)
        #expect(nav.seccion == .conversacion)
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
