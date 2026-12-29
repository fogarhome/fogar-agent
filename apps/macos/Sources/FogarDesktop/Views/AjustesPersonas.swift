import FogarWire
import SwiftUI
import UniformTypeIdentifiers

/// Personas: who is in the home under each role, and beside them the page of the one chosen.
struct AjustesPersonas: View {
    @Environment(AgentLink.self) private var link
    var body: some View { PorCuenta { PaginaPersonas(link.pasarela) } }
}

private struct PaginaPersonas: View {
    @Environment(AgentLink.self) private var link
    @Environment(\.ventanaVisible) private var visible
    @State private var modelo: ModeloHogar
    @State private var eleccion = EleccionPersonas()
    @State private var falloMover: String?

    init(_ p: Pasarela) {
        _modelo = State(initialValue: ModeloHogar(p, esencial: [.yo, .personas, .roles], extra: [.agentes, .aparatos, .hogar, .ejecucion]))
    }

    /// Nothing chosen yet: one's own.
    private var sitio: EleccionPersonas.Sitio? {
        eleccion.sitio ?? (modelo.persona(modelo.alcance?.yo) ?? modelo.personas.first).map { .persona($0.id) }
    }

    var body: some View {
        let _ = cuerpo("PaginaPersonas")
        VStack(spacing: 0) {
            CabeceraPagina(titulo: "Personas") { acciones }
            if modelo.carga == .lista, let a = modelo.alcance {
                GeometryReader { g in
                    HStack(spacing: 0) {
                        ListaPersonas(modelo: modelo, alcance: a, sitio: sitio, moviendo: eleccion.moviendo, fallo: falloMover) { falloMover = nil; eleccion.pedir($0) }
                            .frame(width: min(320, max(232, g.size.width * 0.34)))
                        ficha(a).id(eleccion.vez).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }
            } else {
                VStack { SegunCarga(modelo: modelo) { EmptyView() } }
                    .padding(.horizontal, 28).padding(.top, 16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .carga(modelo, link)
        .preguntaSinGuardar($eleccion.pregunta, puede: eleccion.puede, guardar: eleccion.guardarAntes) {
            // On the next turn: what waited may ask in its turn, and this question is still closing.
            Task { eleccion.descartar() }
        }
        .confirmationDialog(pregunta.titulo, isPresented: Binding(get: { eleccion.mueve != nil }, set: { if !$0 { eleccion.mueve = nil } }), presenting: eleccion.mueve) { m in
            Button("Cambiar el rol") { mover(m) }
            Button("Cancelar", role: .cancel) {}
        } message: { _ in Text(pregunta.texto) }
        // An agent being made goes on by itself: looked at only while it is on screen.
        .task(id: visible && modelo.personas.contains { $0.own_agent?.enMarcha == true }) {
            var fallos = 0
            while !Task.isCancelled, visible, modelo.personas.contains(where: { $0.own_agent?.enMarcha == true }) {
                // Waiting for someone to give OpenClaw's permission is not a matter of seconds.
                let prisa = modelo.personas.contains { $0.own_agent?.enMarcha == true && $0.own_agent?.reason == nil }
                try? await Task.sleep(for: prisa ? Pasarela.espera(fallos: fallos) : .seconds(30))
                if !Task.isCancelled { fallos = await modelo.releer([.personas]) == nil ? 0 : fallos + 1 }
            }
        }
    }

    @ViewBuilder private func ficha(_ a: Alcance) -> some View {
        switch sitio {
        case .persona(let id, let rol):
            if let p = modelo.persona(id) { FichaPersona(modelo: modelo, persona: p, rol: rol, alcance: a, eleccion: eleccion) } else {
                Ficha(titulo: "Esa persona ya no está", notas: []) {}.enlazada(eleccion, sucio: false, puede: false) {}
            }
        case .nueva: PersonaNueva(modelo: modelo, eleccion: eleccion, turno: eleccion.vez)
        case .rol(let id):
            if let r = modelo.roles[id] { FichaRol(modelo: modelo, rol: r, alcance: a, eleccion: eleccion) } else {
                Ficha(titulo: "Ese rol ya no existe", notas: []) {}.enlazada(eleccion, sucio: false, puede: false) {}
            }
        case .rolNuevo(let de): FichaRol(modelo: modelo, copia: de.flatMap { modelo.roles[$0] }, alcance: a, eleccion: eleccion)
        case nil: EmptyView()
        }
    }

    /// Both beside the title; where they do not fit (a narrow window with what waits), in one menu.
    @ViewBuilder private var acciones: some View {
        if modelo.carga == .lista, let a = modelo.alcance {
            let rol = a.tiene("roles"), persona = a.tiene("people")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    if rol { Button("Crear un rol") { eleccion.pedir(.abrir(.rolNuevo(copiaDe: nil))) }.buttonStyle(Pildora(pequena: true)) }
                    if persona { Button("Añadir una persona") { eleccion.pedir(.abrir(.nueva)) }.buttonStyle(Pildora(variante: .principal, pequena: true)) }
                }
                .fixedSize()
                Menu {
                    if persona { Button("Añadir una persona") { eleccion.pedir(.abrir(.nueva)) } }
                    if rol { Button("Crear un rol") { eleccion.pedir(.abrir(.rolNuevo(copiaDe: nil))) } }
                } label: { EtiquetaDesplegable(texto: "Añadir") }
                    .menuStyle(.button).buttonStyle(Pildora(pequena: true)).menuIndicator(.hidden).fixedSize()
            }
        }
    }

    private var pregunta: (titulo: String, texto: String) {
        guard let m = eleccion.mueve, let p = modelo.persona(m.persona), let r = modelo.roles[m.rol] else { return ("", "") }
        return ("¿Pasar a \(p.display_name) a «\(r.name)»?", modelo.roles.diferencia(modelo.roles[p.rol]?.permissions ?? [], r.permissions))
    }

    private func mover(_ m: EleccionPersonas.Movimiento) {
        guard eleccion.moviendo == nil else { falloMover = "Espera a que acabe el cambio de rol anterior y prueba otra vez."; return }
        guard let r = modelo.roles[m.rol], let p = modelo.persona(m.persona) else { falloMover = "Esa persona o ese rol ya no están."; return }
        (eleccion.moviendo, falloMover) = (p.id, nil)
        Task {
            let f = await modelo.escribir(.userUpdate, id: p.id, cuerpo: BorradorPersona.mover(p, a: r.id, modelo.roles), releer: [.personas, .roles])
            let hecho = f == nil || modelo.persona(p.id)?.rol == r.id
            falloMover = hecho ? nil : f.map { "\(p.display_name) no ha pasado a «\(r.name)». \(modelo.motivo($0))" }
            if hecho { AccessibilityNotification.Announcement("\(p.display_name) pasa a «\(r.name)»").post() }
            eleccion.moviendo = nil
        }
    }
}

/// Each role with its people under it. Someone is moved by dropping them on another role, or from their menu.
private struct ListaPersonas: View {
    let modelo: ModeloHogar
    let alcance: Alcance
    let sitio: EleccionPersonas.Sitio?
    let moviendo: String?
    let fallo: String?
    let pedir: (EleccionPersonas.Paso) -> Void
    @State private var arrastrada: Persona?
    @State private var sobre: String?
    @FocusState private var enLista: Bool

    var body: some View {
        let _ = cuerpo("ListaPersonas")
        let grupos = modelo.roles.conGente(modelo.personas)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 10) { ForEach(grupos, id: \.rol.id) { seccion($0.rol, $0.gente) } }
                    // ↑ and ↓ as in the list of Ajustes.
                    .focusable(interactions: .edit).focusEffectDisabled().focused($enLista)
                    .onMoveCommand { d in
                        let todos = grupos.flatMap { g in [EleccionPersonas.Sitio.rol(g.rol.id)] + g.gente.map { .persona($0.id) } }
                        guard d == .up || d == .down, let i = todos.firstIndex(where: elegido) else { return }
                        let j = i + (d == .up ? -1 : 1)
                        if todos.indices.contains(j) { pedir(.abrir(todos[j])) }
                    }
                if modelo.hogar != nil { PieHogar(modelo: modelo).padding(.horizontal, 12) }
            }
            .padding(.leading, 16).padding(.top, 8).padding(.bottom, 24)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let fallo {
                FraseFallo(texto: fallo).padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: Medida.radioBloque).fill(Color.piedra))
                    .overlay(RoundedRectangle(cornerRadius: Medida.radioBloque).strokeBorder(Color.veta, lineWidth: 1))
                    .padding(.leading, 16).padding(.bottom, 12)
                    .onAppear { AccessibilityNotification.Announcement(fallo).post() }
            }
        }
    }

    private func elegido(_ s: EleccionPersonas.Sitio) -> Bool {
        if case .persona(let a, _) = s, case .persona(let b, _) = sitio { a == b } else { s == sitio }
    }

    private func abrir(_ s: EleccionPersonas.Sitio) {
        enLista = true
        if !elegido(s) { pedir(.abrir(s)) }
    }

    private func seccion(_ rol: Rol, _ gente: [Persona]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { abrir(.rol(rol.id)) } label: {
                FilaPersona(nombre: rol.name, nota: "Permisos", fuerte: true, elegida: elegido(.rol(rol.id)), foco: enLista)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(rol.name), permisos")
            .accessibilityAddTraits(elegido(.rol(rol.id)) ? [.isHeader, .isSelected] : .isHeader)
            VStack(alignment: .leading, spacing: 0) {
                if gente.isEmpty { Text("Nadie todavía").meta().padding(.horizontal, 12).padding(.vertical, 8) }
                ForEach(gente) { persona($0) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 6)
            .overlay(alignment: .leading) { Rectangle().fill(Color.veta).frame(width: 1) }
            .padding(.leading, 12)
        }
        .background {
            if sobre == rol.id {
                RoundedRectangle(cornerRadius: Medida.radioNodo).fill(Color.velo).strokeBorder(Color.huesoSuave, lineWidth: 2)
            }
        }
        .contentShape(Rectangle())
        .onDrop(of: [.text], delegate: SueltaEnRol(rol: rol.id, sobre: $sobre, vale: { moviendo == nil && arrastrada.map { alcance.destinos($0).contains(rol) } ?? false }) { info in
            guard let p = arrastrada else { return }
            arrastrada = nil
            EleccionPersonas.trae(info.itemProviders(for: [.text]), a: p.display_name) { pedir(EleccionPersonas.paso(de: p, a: rol.id, modelo.roles)) }
        })
    }

    private func persona(_ p: Persona) -> some View {
        let destinos = moviendo == nil ? alcance.destinos(p) : []
        let mover = ForEach(destinos) { r in Button(r.name) { pedir(EleccionPersonas.paso(de: p, a: r.id, modelo.roles)) } }
        let fila = FilaPersona(nombre: p.display_name, nota: p.nota, elegida: elegido(.persona(p.id)), foco: enLista, ocupada: moviendo == p.id)
            // Not a button: it would keep the drag for itself.
            .onTapGesture { abrir(.persona(p.id)) }
            .contextMenu { if !destinos.isEmpty { Menu("Pasar a otro rol") { mover } } }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(elegido(.persona(p.id)) ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { abrir(.persona(p.id)) }
        return Group {
            if destinos.isEmpty { fila } else {
                fila.onDrag {
                    arrastrada = p
                    return NSItemProvider(object: p.display_name as NSString)
                }
            }
        }
    }
}

private struct FilaPersona: View {
    let nombre, nota: String
    var fuerte = false
    let elegida, foco: Bool
    var ocupada = false
    @State private var hover = false

    var body: some View {
        let _ = cuerpo("FilaPersona")
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(nombre).font(Tipo.texto(fuerte ? 15 : 14, peso: fuerte ? 600 : 500)).foregroundStyle(Color.hueso).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if ocupada { Giro().frame(width: 14, height: 14) } else { Text(nota).meta().lineLimit(4).multilineTextAlignment(.trailing) }
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
        .frame(minHeight: fuerte ? 36 : 40)
        .background(RoundedRectangle(cornerRadius: Medida.radioNodo).fill(elegida ? Color.veloAlto : hover ? .velo : .clear))
        .overlay { if elegida, foco { RoundedRectangle(cornerRadius: Medida.radioNodo).strokeBorder(Color.huesoSuave, lineWidth: 2) } }
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }
}

/// A role that takes who is dropped on it. One that cannot does not light up, and the drop goes back.
/// (`dropDestination` cannot tell who is coming until it is dropped.)
private struct SueltaEnRol: DropDelegate {
    let rol: String
    @Binding var sobre: String?
    let vale: () -> Bool
    let soltar: (DropInfo) -> Void

    func validateDrop(info: DropInfo) -> Bool { vale() }
    func dropEntered(info: DropInfo) { if vale() { sobre = rol } }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: vale() ? .move : .forbidden) }
    func dropExited(info: DropInfo) { if sobre == rol { sobre = nil } }
    func performDrop(info: DropInfo) -> Bool {
        sobre = nil
        guard vale() else { return false }
        soltar(info)
        return true
    }
}

/// What is everybody's: where the home's notices sound, who attends what is shared, and whose memory is.
private struct PieHogar: View {
    let modelo: ModeloHogar
    @Environment(AgentLink.self) private var link
    @State private var guardando = false
    @State private var fallo: String?

    var body: some View {
        let _ = cuerpo("PieHogar")
        let elegido = modelo.hogar?.notify_client_id
        VStack(alignment: .leading, spacing: 14) {
            Rectangle().fill(Color.veta).frame(height: 1)
            if link.puede("settings") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Avisos del hogar en…").font(Tipo.texto(14, peso: 550)).foregroundStyle(Color.hueso)
                    if modelo.sinLeer[.aparatos] != nil { Text("No se han podido leer los dispositivos para elegir dónde suenan.").meta() } else {
                        SelectorPildora(titulo: "Avisos del hogar en", opciones: [("", "Ninguno")] + modelo.dondeAvisar, vacio: "Un dispositivo que ya no está", elegida: elegido ?? "", elegir: elegir)
                            .disabled(guardando)
                        if elegido == nil { Text("Sin uno elegido, los recordatorios no suenan en ningún sitio: solo se leen.").meta() }
                    }
                    if let fallo { FraseFallo(texto: fallo) }
                }
            }
            if modelo.personas.contains(where: { $0.agent_shared == true }) {
                Text("Quienes tienen el agente «compartido» hablan con el mismo: su memoria es común aunque las conversaciones sean privadas, y puede contar en un sitio algo dicho en otro. Para separarlos, dale a cada persona su agente.").meta()
            }
            if let a = modelo.hogar?.agent { Text("Lo común lo atiende «\(a)».").meta() }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func elegir(_ id: String) {
        guard id != modelo.hogar?.notify_client_id ?? "" else { return }
        guardando = true
        Task {
            let f = await modelo.escribir(.homeUpdate, cuerpo: ["notify_client_id": id.isEmpty ? NSNull() : id as Any], releer: [.hogar, .aparatos])
            // Without an answer, what was read again tells whether it was done.
            fallo = f.flatMap { modelo.hogar?.notify_client_id ?? "" == id ? nil : modelo.motivo($0) }
            guardando = false
        }
    }
}
