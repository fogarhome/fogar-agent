import FogarWire
import SwiftUI

/// A role: who has it and what it lets them do.
struct FichaRol: View {
    let modelo: ModeloHogar
    /// nil: a new one.
    let rol: Rol?
    let alcance: Alcance
    let eleccion: EleccionPersonas
    let turno: Int
    @State private var base: BorradorRol
    @State private var b: BorradorRol
    @State private var guardando = false
    /// Of what is under way, the save: that one ends by itself with what waits.
    @State private var enviando = false
    @State private var fallo: String?
    @State private var falloRol: String?
    /// Which role a new one starts from.
    @State private var parte: String
    @State private var quita = false

    init(modelo: ModeloHogar, rol: Rol? = nil, copia: Rol? = nil, alcance: Alcance, eleccion: EleccionPersonas) {
        (self.modelo, self.rol, self.alcance, self.eleccion, turno) = (modelo, rol, alcance, eleccion, eleccion.vez)
        let parte = copia?.id ?? "member"
        let inicial = rol.map { BorradorRol(nombre: $0.name, permisos: $0.permissions) } ?? BorradorRol(permisos: modelo.roles.partir(de: parte, alcance))
        _parte = State(initialValue: parte)
        _base = State(initialValue: inicial)
        _b = State(initialValue: copia.map { BorradorRol(nombre: "Copia de \($0.name)", permisos: inicial.permisos) } ?? inicial)
    }

    private var gente: [Persona] { modelo.roles.conGente(modelo.personas).first { $0.rol.id == rol?.id }?.gente ?? [] }
    private var cambios: [String: Any] { b.cambios(desde: base) }
    private var errorNombre: String? {
        if b.nombreLimpio.isEmpty { return "Pon un nombre" }
        if b.nombreLimpio.count > 60 { return "Es demasiado largo" }
        let otro = modelo.roles.roles.contains { $0.id != rol?.id && $0.name.caseInsensitiveCompare(b.nombreLimpio) == .orderedSame }
        return otro ? "Ya hay un rol con ese nombre" : nil
    }

    var body: some View {
        let mio = modelo.persona(alcance.yo)?.rol
        let edita = rol.map { alcance.edita($0, mio: mio) } ?? alcance.tiene("roles")
        Ficha(titulo: rol?.name ?? "Crear un rol", notas: [nota(mio, edita)]) {
            let conNombre = rol?.builtin != true && edita
            if conNombre {
                Grupo {
                    VStack(spacing: 0) {
                        CampoForma(titulo: "Nombre del rol", texto: $b.nombre, error: cambios.isEmpty ? nil : errorNombre)
                        if rol == nil {
                            FilaForma(titulo: "Partir de") {
                                SelectorPildora(titulo: "Partir de", opciones: modelo.roles.roles.map { ($0.id, $0.name) }, elegida: parte) {
                                    (parte, b.permisos) = ($0, modelo.roles.partir(de: $0, alcance))
                                }
                            }
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
            if let rol { quien(rol) }
            ForEach(modelo.roles.grupos, id: \.nombre) { g in
                Grupo(titulo: g.nombre) {
                    ForEach(g.permisos) { p in
                        let bloqueo = edita ? alcance.bloqueo(p, con: b.permisos) : nil
                        let marcado = b.permisos.contains(p.id)
                        if p.id != g.permisos.first?.id { Separador() }
                        FilaInterruptor(titulo: p.label, detalle: bloqueo ?? p.hint.flatMap { $0.isEmpty ? nil : $0 },
                                        encendido: Binding(get: { marcado }, set: { b.permisos = modelo.roles.alternar(b.permisos, p.id, $0) }))
                            // What is there can always be taken away.
                            .disabled(!edita || bloqueo != nil && !marcado)
                    }
                }
            }
            if let rol, alcance.tiene("roles") { este(rol, edita) }
        }
        .barraGuardar(rol == nil || !cambios.isEmpty, boton: rol == nil ? "Crear" : "Guardar", puede: errorNombre == nil, guardando: guardando, fallo: fallo, aviso: aviso,
                      margen: Ficha<EmptyView>.margen, guardar: guardar, descartar: { if rol == nil { eleccion.pedir(.abrir(nil)) } else { (b, fallo) = (base, nil) } })
        .onChange(of: rol) { _, r in
            guard let r else { return }
            let nuevo = BorradorRol(nombre: r.name, permisos: r.permissions)
            (b, base) = (b.sobre(nuevo, desde: base, modelo.roles), nuevo)
        }
        .enlazada(eleccion, sucio: !cambios.isEmpty, puede: errorNombre == nil, guardar: guardar)
        .confirmationDialog(rol?.builtin == true ? "¿Dejar «\(rol?.name ?? "")» como venía?" : "¿Borrar el rol «\(rol?.name ?? "")»?", isPresented: $quita) {
            Button(rol?.builtin == true ? "Dejarlo como venía" : "Borrar", role: .destructive, action: quitar)
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text(rol?.builtin == true ? "\(gente.isEmpty ? "" : "Afecta a \(nombres). ")Se pierden tus ajustes." : "No lo tiene nadie. No se puede deshacer.")
        }
    }

    /// Who a change of permissions reaches and what it is, before it is saved.
    private var aviso: String? {
        guard rol != nil, cambios["permissions"] != nil else { return nil }
        return (gente.isEmpty ? "No lo tiene nadie todavía.\n" : "Afecta a \(nombres).\n") + modelo.roles.diferencia(base.permisos, b.permisos)
    }

    private var nombres: String {
        let n = gente.map(\.display_name)
        return n.count > 6 ? "\(n.count) personas" : Textos.enumerar(n)
    }

    private func nota(_ mio: String?, _ edita: Bool) -> String {
        guard let rol else { return "Un rol propio de este Fogar. Luego se lo pones a quien quieras." }
        if rol.id == "owner" { return "De serie. Puede con todo y no se cambia." }
        if rol.id == mio { return "Es el tuyo: lo cambia otra persona." }
        if !alcance.tiene("roles") { return "Lo cambia quien pueda crear y asignar roles." }
        if !edita { return "Puede algo que tú no, así que lo cambia un dueño." }
        return !rol.builtin ? "Un rol propio de este Fogar." : rol.adjusted ? "De serie, ajustado." : "De serie. Se puede ajustar y volver a como venía."
    }

    @ViewBuilder private func quien(_ rol: Rol) -> some View {
        let otras = modelo.personas.filter { alcance.destinos($0).contains(rol) }
        Grupo(titulo: "Quién lo tiene") {
            if gente.isEmpty { Text("Nadie todavía").meta().modifier(EnFila()) }
            Filas(datos: gente) { p in FilaAbrir(titulo: p.display_name) { eleccion.pedir(.abrir(.persona(p.id))) } }
            if !otras.isEmpty {
                Separador()
                FilaForma(titulo: "Pasar a alguien a este rol") {
                    SelectorPildora(titulo: "Pasar a alguien a este rol", opciones: otras.map { ($0.id, "\($0.display_name) · ahora \(modelo.roles[$0.rol]?.name ?? "sin rol")") },
                                    vacio: "Elige a una persona", elegida: nil) { id in
                        if let p = modelo.persona(id) { eleccion.pedir(EleccionPersonas.paso(de: p, a: rol.id, modelo.roles)) }
                    }
                    .disabled(eleccion.moviendo != nil)
                }
                .padding(.vertical, 5)
            }
        }
    }

    private func este(_ rol: Rol, _ edita: Bool) -> some View {
        Grupo(titulo: "Este rol") {
            FilaAjuste(titulo: "Hacer una copia", detalle: "Empieza otro rol con estos permisos.") {
                Button("Copiar") { eleccion.pedir(.abrir(.rolNuevo(copiaDe: rol.id))) }.buttonStyle(Pildora(pequena: true))
            }
            if edita, rol.adjusted {
                Separador()
                FilaAjuste(titulo: "Volver a como venía", detalle: "Se pierden tus ajustes.") {
                    Button("Volver…") { quita = true }.buttonStyle(Pildora(pequena: true, ocupado: guardando)).disabled(guardando)
                }
            } else if edita, !rol.builtin {
                Separador()
                FilaAjuste(titulo: "Borrar rol", detalle: gente.isEmpty ? "No lo tiene nadie." : "Para borrarlo, pasa antes a \(nombres) a otro rol.") {
                    Button("Borrar…") { quita = true }.buttonStyle(Pildora(pequena: true, ocupado: guardando)).disabled(guardando || !gente.isEmpty)
                }
            }
            if let falloRol { Separador(); FraseFallo(texto: falloRol).modifier(EnFila()) }
        }
    }

    private func guardar() {
        guard !guardando else { if !enviando { fallo = eleccion.ocupada(turno) }; return }
        guard errorNombre == nil else { eleccion.falla(turno); return }
        (guardando, enviando, fallo) = (true, true, nil)
        let enviado = b, viejo = base, nombre = b.nombreLimpio
        var cuerpo = b.cambios(desde: base)
        if rol == nil { cuerpo["permissions"] = b.permisos }
        Task { [cuerpo] in
            let f = await modelo.escribir(rol == nil ? .roleCreate : .roleUpdate, id: rol?.id, cuerpo: cuerpo, releer: [.roles])
            (guardando, enviando) = (false, false)
            if rol == nil {
                if f == nil || f?.incierta == true, let r = modelo.roles.roles.first(where: { $0.name == nombre }) { eleccion.acaba(turno, abre: .abrir(.rol(r.id))) } else {
                    eleccion.falla(turno)
                    fallo = f.map(modelo.motivo) ?? "Se ha creado, pero la lista no se ha podido leer. Vuelve a abrir Personas."
                }
                return
            }
            let leido = rol.flatMap { modelo.roles[$0.id] }.map { BorradorRol(nombre: $0.name, permisos: $0.permissions) } ?? viejo
            if f == nil || f?.incierta == true && enviado.cambios(desde: leido).isEmpty {
                let r = enviado.sobre(leido, desde: viejo, modelo.roles)
                let limpio = b == enviado
                (b, base) = (limpio ? r : b.sobre(r, desde: enviado, modelo.roles), r)
                AccessibilityNotification.Announcement("Guardado").post()
                eleccion.acaba(turno, limpio: limpio)
            } else {
                fallo = f.map(modelo.motivo)
                eleccion.falla(turno)
            }
        }
    }

    private func quitar() {
        guard let rol else { return }
        (guardando, falloRol) = (true, nil)
        Task {
            let f = await modelo.quitar(.roleDelete, id: rol.id, releer: [.roles]) {
                modelo.roles[rol.id].map { !rol.builtin || $0.adjusted } ?? false
            }
            guardando = false
            if let f { falloRol = f } else if !rol.builtin { eleccion.acaba(turno, abre: .abrir(nil)) }
        }
    }
}
