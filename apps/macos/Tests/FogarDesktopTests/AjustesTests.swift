import Testing
@testable import FogarDesktop

@Suite struct AjustesTests {
    @Test func registradoNoEsLoMismoQueEnMarcha() {
        // It answers, with another version: not «parado», and not «en marcha» either.
        let otra = Textos.agenteTitulo(.activo, enlace: .versionMismatch(agent: 1))
        #expect(otra == Textos.titular(.versionMismatch(agent: 1)).titulo)
        #expect(Textos.agenteTitulo(.activo, enlace: .notRunning) == "El agente no está en marcha")
        #expect(Textos.agenteNoArranca(.activo) == nil && Textos.agenteNoArranca(.noIncluido) == nil)
        #expect(Textos.agenteNoArranca(.pendienteAprobacion) != nil && Textos.agenteNoArranca(.desactivado) != nil)
    }
}
