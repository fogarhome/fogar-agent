import CoreText
import Foundation
import Testing
@testable import FogarDesktop

@Suite struct TipografiaTests {
    /// Asked by the wrong family name, the app silently falls back to the system face.
    @Test(arguments: [("Figtree", "figtree-latin-wght-normal"), ("Unbounded", "unbounded-latin-wght-normal")])
    func lasLetrasDeLaMarcaCargan(familia: String, fichero: String) {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Resources/Fonts/\(fichero).woff2").standardizedFileURL
        CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        #expect(Tipo.instancia(familia, 15, peso: 550) != nil)
    }
}
