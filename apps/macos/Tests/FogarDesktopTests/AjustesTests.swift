import AppKit
import Carbon.HIToolbox
import Testing
@testable import FogarDesktop

@Suite struct AjustesTests {
    @Test func cadaAtajoSeDibujaTeclaATecla() {
        #expect(AtajoDictado.fn.teclas == ["🌐 Fn"])
        #expect(AtajoDictado(tecla: UInt16(kVK_RightCommand)).teclas == ["⌘ derecho"])
        #expect(AtajoDictado(UInt16(kVK_Space), [.option, .shift]).teclas == ["⌥", "⇧", "Espacio"])
        // A key without a name keeps its words together.
        #expect(AtajoDictado(200, [.control, .option]).teclas == ["⌃", "⌥", "tecla 200"])
    }

    @Test func elResumenDelVocabularioCuentaEnSingular() {
        #expect(Textos.vocabularioResumen(palabras: 1, correcciones: 0) == "1 palabra, 0 correcciones")
        #expect(Textos.vocabularioResumen(palabras: 0, correcciones: 0) == nil)
        #expect(Textos.vocabularioResumen(palabras: 4, correcciones: 1) == "4 palabras, 1 corrección")
    }

    @Test func registradoNoEsLoMismoQueEnMarcha() {
        // It answers, with another version: not «parado», and not «en marcha» either.
        let otra = Textos.agenteTitulo(.activo, enlace: .versionMismatch(agent: 1))
        #expect(otra == Textos.titular(.versionMismatch(agent: 1)).titulo)
        #expect(Textos.agenteTitulo(.activo, enlace: .notRunning) == "El agente no está en marcha")
        #expect(Textos.agenteNoArranca(.activo) == nil && Textos.agenteNoArranca(.noIncluido) == nil)
        #expect(Textos.agenteNoArranca(.pendienteAprobacion) != nil && Textos.agenteNoArranca(.desactivado) != nil)
    }
}
