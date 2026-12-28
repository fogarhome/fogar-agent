import Observation

/// What is open beside the list of Personas, and what waits while the person is asked about what
/// they have not saved: every way out of a page (another one, moving someone) goes through `pedir`.
@Observable final class EleccionPersonas {
    enum Sitio: Hashable {
        /// `rol`: with that role proposed, not saved.
        case persona(String, rol: String? = nil)
        case nueva, rol(String)
        /// A new role, maybe a copy of that one.
        case rolNuevo(copiaDe: String?)
    }

    enum Paso: Equatable {
        /// nil: one's own page.
        case abrir(Sitio?)
        case mover(Movimiento)
    }

    /// Someone to another role, asked before it is done.
    struct Movimiento: Equatable { let persona, rol: String }

    private(set) var sitio: Sitio?
    /// Each opening starts from scratch. What a page had under way ends with its own turn: if another is open by then, nothing moves.
    private(set) var vez = 0
    /// Said by the open page: it has something unsaved, and it could be saved as it is.
    var sucio = false
    var puede = false
    var pregunta = false
    /// «Guardar» was chosen in the question: the open page saves, and then what waited goes on.
    private(set) var guarda = false
    var mueve: Movimiento?
    private var espera: Paso?

    func pedir(_ p: Paso) {
        if sucio { (espera, pregunta) = (p, true) } else { hacer(p) }
    }

    func guardarAntes() { guarda = true }

    func descartar() { if let espera { hacer(espera) } }

    /// The page of that turn finished what it was doing. `limpio` false: something was typed meanwhile, so it stays.
    func acaba(_ turno: Int, limpio: Bool = true, abre: Paso? = nil) {
        guard turno == vez else { return }
        let p = guarda ? espera : abre
        guarda = false
        if limpio, let p { hacer(p) }
    }

    func falla(_ turno: Int) { if turno == vez { guarda = false } }

    private func hacer(_ p: Paso) {
        // Asking about a move does not touch the open page, unless what it had was just given up.
        if sucio { vez += 1 }
        (espera, sucio, guarda) = (nil, false, false)
        switch p {
        case .abrir(let s): (sitio, vez) = (s, vez + 1)
        case .mover(let m): mueve = m
        }
    }

    /// How someone goes to another role: asked and done, or, when their agents have to be chosen
    /// first (who stops being an owner had them all), in their page with the role proposed.
    static func paso(de p: Persona, a rol: String, _ roles: Roles) -> Paso {
        let base = BorradorPersona(p)
        var b = base
        b.pasar(a: rol, base: base)
        let falta = p.own_agent == nil && b.faltanAgentes(roles, base: base) != nil
        return falta ? .abrir(.persona(p.id, rol: rol)) : .mover(.init(persona: p.id, rol: rol))
    }
}
