import AppKit
import Testing
@testable import FogarDesktop

@Suite struct Lanzamiento {
    /// Only the agent's argument leaves the window out; a normal launch does not change.
    @Test func soloElArgumentoDelAgenteQuitaLaVentana() {
        #expect(DelegadoApp.soloAviso(["/Applications/Fogar.app/Contents/MacOS/FogarDesktop", "--solo-aviso"]))
        #expect(!DelegadoApp.soloAviso(["/Applications/Fogar.app/Contents/MacOS/FogarDesktop"]))
        #expect(!DelegadoApp.soloAviso(["--solo-aviso"]), "the first one is the program")
        #expect(!DelegadoApp.soloAviso(["x", "--solo-avisos"]))
    }

    @Test func soloLaPersonaAbreLaVentana() {
        for conVentana in [false, true] {
            for oculta in [false, true] {
                #expect(DelegadoApp.reapertura(activa: true, conVentana: conVentana, oculta: oculta) == .abrir)
            }
        }
        // Not active: the agent's `open -g`, or a click whose activation is still to come.
        #expect(DelegadoApp.reapertura(activa: false, conVentana: false, oculta: false) == .alMenu)
        #expect(DelegadoApp.reapertura(activa: false, conVentana: true, oculta: false) == .nada)
        #expect(DelegadoApp.reapertura(activa: false, conVentana: false, oculta: true) == .nada, "⌘H keeps its Dock icon")
    }

    /// Asked for before the app can open it: kept, and only once.
    @Test func unClicTempranoNoSePierde() async {
        let d = DelegadoApp()
        var veces = 0
        d.abrirVentana()
        d.abridor = { veces += 1 }
        #expect(await esperar { veces == 1 })
        d.abridor = { veces += 10 }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(veces == 1)
    }

    /// The activation may come late, but one that nobody asked for opens nothing.
    @Test func laActivacionTardiaAbreLaVentana() {
        let d = DelegadoApp()
        var veces = 0
        d.abridor = { veces += 1 }
        let activada = Notification(name: NSApplication.didBecomeActiveNotification)
        d.applicationDidBecomeActive(activada)
        #expect(veces == 0)
        d.pedida = Date()
        d.applicationDidBecomeActive(activada)
        d.applicationDidBecomeActive(activada)
        #expect(veces == 1)
        d.pedida = Date(timeIntervalSinceNow: -60)
        d.applicationDidBecomeActive(activada)
        #expect(veces == 1)
    }
}
