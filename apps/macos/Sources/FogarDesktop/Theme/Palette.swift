import AppKit
import SwiftUI
import FogarWire

/// fogar-brand tokens (`marca/paleta.css`, «Lousa con humo de monte») plus the dashboard's own
/// (`web/src/styles/tokens.css`). Dark is the brand; the light values are a derived variant
/// (the owner chose «follow the system», 2026-11-14): proposed, not voted in fogar-brand. Text pairs
/// are AA (4.5:1) on `noche`, `piedra` and `piedraAlta`; the values and their sources are in
/// apps/macos/DESIGN.md. Increase Contrast swaps in the stronger lines and veils (`alto:`).
extension Color {
    // Materia
    static let noche = dyn(0x0B1012, 0xF1ECE3)
    static let piedra = dyn(0x12191B, 0xE7E1D6)
    static let piedraAlta = dyn(0x1A2325, 0xDDD6C9)
    /// The person's bubble: it stands out from the room's green.
    static let burbuja = dyn(0x34403D, 0xDDD6C9)
    /// The room's green (`FondoSala`), from its brightest to the night.
    static let salaAlta = dyn(0x20332C, 0xDFE8D9)
    static let salaMedia = dyn(0x16231F, 0xE8EADD)
    static let salaBaja = dyn(0x0F1818, 0xEEEBE0)
    /// The chat list over the room: darker than the chat, so the eye goes to the chat.
    static let columna = dyn(0x0D1314, 0xEAE5DA)
    static let veta = dyn(0x2F3B3A, 0xCBC3B4, alto: (0x8B969F, 0x4E5961))
    static let hueso = dyn(0xECE6DC, 0x0B1012)
    static let huesoSuave = dyn(0xC2C9C8, 0x353F43)
    static let huesoTenue = dyn(0xA3AEB1, 0x4E5961)

    // Acción: el botón principal es la tinta invertida.
    static let accion = dyn(0xECE6DC, 0x0B1012)
    static let accionAlta = dyn(0xFFF8EE, 0x1F2A2D)
    static let sobreAccion = dyn(0x0B1012, 0xF1ECE3)
    static let velo = dyn(0xECE6DC, 0x0B1012, alpha: 0.08, lightAlpha: 0.06, altoAlpha: 0.24)
    static let veloAlto = dyn(0xECE6DC, 0x0B1012, alpha: 0.12, lightAlpha: 0.10, altoAlpha: 0.32)
    /// A text action while pressed: one step over its hover.
    static let veloPulsado = dyn(0xECE6DC, 0x0B1012, alpha: 0.18, lightAlpha: 0.15, altoAlpha: 0.42)
    /// The outline of a control whose outline is what identifies it (the text box): 3:1 on `noche`,
    /// `piedra` and the room's green (WCAG 1.4.11).
    static let bordeControl = dyn(0x6E7B81, 0x7D776C, alto: (0xB8BEC2, 0x353F43))
    /// The outline of the file that is open, on its own row: 3:1 also over the veil it has under the pointer.
    static let archivoAbierto = dyn(0xA3AEB1, 0x4E5961, alto: (0xECE6DC, 0x0B1012))
    /// Links, and only links (HIG Color: one colour, one meaning): the brand's sky blue, always
    /// underlined (it is under 3:1 against the text around it, WCAG 1.4.1).
    static let enlace = dyn(0x78B8F0, 0x1A5C96)

    // The shortcut's keys in Ajustes, solid and lit from above.
    static let teclaAlta = dyn(0x53615F, 0xFBF8F2)
    static let teclaBaja = dyn(0x2C3736, 0xDDD6C9)

    // Estados: planos, siempre con su icono y su texto.
    static let degradado = dyn(0xE6DF7A, 0x6F6200)
    /// Only what failed (the dashboard's status-marks): the broken arch and its phrase.
    static let error = dyn(0xFF8DB4, 0xA51F55)

    /// A pull request's state, in GitHub's own colours (Primer `fg.success`, `fg.muted`,
    /// `fg.done`, `fg.danger`): only on its glyph, always with the state in words. ≥ 4.2:1 on
    /// `noche` in both themes.
    static func github(_ e: WireGithubState) -> Color {
        switch e {
        case .open: githubAbierta
        case .draft: githubBorrador
        case .merged: githubFusionada
        case .closed: githubCerrada
        }
    }
    static let githubAbierta = dyn(0x3FB950, 0x1A7F37)
    static let githubBorrador = dyn(0x9198A1, 0x59636E)
    static let githubFusionada = dyn(0xA371F7, 0x8250DF)
    static let githubCerrada = dyn(0xF85149, 0xD1242F)

    // Luz (solo línea viva, fondo vivo y el foco de lo que pasa ahora)
    static let rescoldo = Color(hex: 0x5A1A10)
    static let ascua = Color(hex: 0xB8361A)
    static let llama = Color(hex: 0xEE6A2C)
    static let chispa = Color(hex: 0xFFE1B8)

    /// `vidrio-fino`: the dashboard's node glass, thin enough for the living background to show.
    static let vidrioFino = dyn(0x12191B, 0xFBF8F2, alpha: 0.42, lightAlpha: 0.62)

    init(hex: UInt32, alpha: Double = 1) {
        self.init(.sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255, opacity: alpha)
    }

    private static func dyn(_ dark: UInt32, _ light: UInt32, alpha: Double = 1, lightAlpha: Double? = nil,
                            alto: (UInt32, UInt32)? = nil, altoAlpha: Double? = nil) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [.darkAqua, .aqua, .accessibilityHighContrastDarkAqua,
                                                    .accessibilityHighContrastAqua])
            let isDark = match == .darkAqua || match == .accessibilityHighContrastDarkAqua
            let isAlto = match == .accessibilityHighContrastDarkAqua || match == .accessibilityHighContrastAqua
            var hex = isDark ? dark : light
            var a = isDark ? alpha : (lightAlpha ?? alpha)
            if isAlto, let alto { hex = isDark ? alto.0 : alto.1 }
            if isAlto, let altoAlpha { a = altoAlpha }
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: a)
        })
    }
}

/// Spacing, radii and timing from the dashboard tokens.
enum Medida {
    static let radioChip: CGFloat = 10
    static let radioNodo: CGFloat = 12
    static let radioBloque: CGFloat = 14
    static let radioVidrio: CGFloat = 18
    static let pulsar = 0.12
    static let rapido = 0.16
    static let base = 0.24
    /// The chat's widest reply line and person's bubble (DESIGN.md, Thread rhythm and measure).
    static let prosa: CGFloat = 880
    static let burbuja: CGFloat = 680
    /// A disabled control: dimmed, its shape kept.
    static let apagado = 0.42
}
