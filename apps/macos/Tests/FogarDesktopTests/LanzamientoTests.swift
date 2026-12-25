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
}
