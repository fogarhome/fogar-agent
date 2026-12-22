import FogarWire
import Foundation

/// What the vocabulary says: the «Aprendido · Deshacer» notice and «Mi vocabulario» in Ajustes.
/// Same voice as the rest of `Textos`: Spanish, short, one sentence for what the person can do.
extension Textos {
    /// One sentence per reason a vocabulary request gave nothing (`vocabulary_refused`).
    static func vocabulario(_ f: WireVocabularyFailure) -> String {
        switch f {
        case .unsupported: "Este gateway todavía no aprende vocabulario."
        case .personRequired: "Entra con tu cuenta para ver tu vocabulario."
        case .tooManyWrites: "Has hecho muchos cambios seguidos. Espera un minuto y prueba otra vez."
        case .full: "Tu vocabulario está lleno. Borra alguna palabra o regla para añadir más."
        case .conflict: "Ya tienes una regla para esas palabras con otro texto. Bórrala primero."
        case .invalid: "Eso no se puede guardar. Prueba con otro texto."
        case .missingScope: "Tu cuenta no puede cambiar su vocabulario. Pídeselo a quien administra Fogar."
        case .notReady: "El gateway no ha contestado. Prueba otra vez en un momento."
        case .busy: rechazo("engine busy")
        }
    }

    /// A word, or a rule as «oído → escrito». `nil` for a row that lacks its text (never shown).
    static func entrada(_ e: WireVocabularyEntry) -> String? {
        switch e.kind {
        case .term:
            return e.term
        case .rule:
            guard let de = e.from, let a = e.to else { return nil }
            return "\(de) → \(a)"
        }
    }

    /// Up to this many entries the notice lists them; more, it counts them.
    static let aprendidoListadoMax = 3

    /// The notice: «Aprendido: main», «Aprendido: mina → main», «Aprendido: main, mina → main» or,
    /// past `aprendidoListadoMax`, «Aprendido: 5 cambios». `nil`: nothing readable to say.
    static func aprendido(_ entradas: [WireVocabularyEntry]) -> String? {
        let textos = entradas.compactMap(entrada)
        guard !textos.isEmpty else { return nil }
        if textos.count <= aprendidoListadoMax { return "Aprendido: " + textos.joined(separator: ", ") }
        return "Aprendido: \(textos.count) cambios"
    }

    static let deshacer = "Deshacer"
    static let deshecho = "Deshecho"
    static let deshacerAyuda = "Borra de tu vocabulario lo que se acaba de aprender"
    /// What VoiceOver calls the notice.
    static let aprendidoEtiqueta = "Vocabulario aprendido"

    /// «Deshacer» was refused or failed: `motivo` is one of the sentences above.
    static func noSePudoDeshacer(_ motivo: String) -> String { "No se pudo deshacer. \(motivo)" }

    /// Under the first notice ever (the person's own sentence on what Fogar does, and where to see it).
    static let aprendidoExplicacion = "Fogar aprende de cómo corriges lo que dictas. Puedes verlo y borrarlo en Ajustes → Voz → Mi vocabulario."
    static let aprendidoAbrir = "Abrir Mi vocabulario"

    // MARK: Mi vocabulario

    static let vocabularioTitulo = "Mi vocabulario"
    static let vocabularioIntro = "Palabras y reglas que Fogar usa para escribir bien lo que dictas. Las aprende de cómo corriges, o las añades tú."
    static let vocabularioCargando = "Cargando tu vocabulario…"
    static let vocabularioReintentar = "Reintentar"
    static let palabrasTitulo = "Palabras"
    static let reglasTitulo = "Reglas"
    static let reglasAyuda = "oído → escrito"
    static let sinPalabras = "Aún no hay palabras."
    static let sinReglas = "Aún no hay reglas."
    static let vocabularioAprendida = "aprendida"
    static let vocabularioBorrar = "Borrar"
    static let anadirPalabraEtiqueta = "Añadir una palabra"
    static let anadirPalabraPista = "Un nombre, una marca o un término que Fogar suele escribir mal."
    static let anadirPalabraBoton = "Añadir palabra"
    static let reglaOidoEtiqueta = "Lo que Fogar oye"
    static let reglaEscritoEtiqueta = "Lo que debe escribir"
    static let reglaPista = "Cada vez que oiga lo primero, escribirá lo segundo."
    static let anadirReglaBoton = "Añadir regla"

    /// What is wrong with a text before it is sent (the gateway has the last word on the rest).
    static func textoNoValido(_ e: Vocabulario.TextoNoValido) -> String {
        switch e {
        case .vacio: "Escribe algo antes de añadirlo."
        case .largo: "Es demasiado largo. Acórtalo un poco."
        }
    }
}
