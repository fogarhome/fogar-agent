import FogarWire
import SwiftUI

/// Dispositivos de todos: every device of the home, how a new one gets in, and what each may do.
struct AjustesDispositivosTodos: View {
    @Environment(AgentLink.self) private var link
    var body: some View { PorCuenta { PaginaAparatos(link.pasarela) } }
}

private struct PaginaAparatos: View {
    @Environment(AgentLink.self) private var link
    @State private var modelo: ModeloHogar
    @State private var abierto: String?
    @State private var desactivados = false
    @State private var arriba = true
    @State private var busca = ""
    @State private var empareja = false
    @State private var crea = false
    @State private var clave: ClaveNueva?
    @State private var creada: ClaveNueva?

    init(_ p: Pasarela) {
        _modelo = State(initialValue: ModeloHogar(p, esencial: [.yo, .aparatos], extra: [.personas, .agentes, .familias]))
    }

    var body: some View {
        Group {
            if let abierto {
                if let a = modelo.aparato(abierto) { FichaDispositivo(modelo: modelo, aparato: a, clave: $clave) { self.abierto = nil }.id(abierto) } else {
                    Pagina(titulo: "Dispositivos de todos", volver: ("Dispositivos de todos", { self.abierto = nil })) {
                        Grupo { FilaAjuste(titulo: "Ese aparato ya no está") {} }
                    }
                }
            } else { lista }
        }
        .modifier(SitioAcciones(caben: 900, arriba: $arriba))
        .carga(modelo, link)
        // Here, so that no change of page takes the key away before it is copied.
        .sheet(item: $clave) { HojaClave(clave: $0) }
        .declaraSinGuardar(clave != nil || creada != nil)
        .sheet(isPresented: $empareja, onDismiss: { Task { await modelo.releer([.aparatos]) } }) {
            HojaEmparejar(modelo.pasarela, mios: Set(modelo.yo?.permissions ?? [])) { id in
                await modelo.releer([.aparatos])
                if let id, modelo.aparato(id) != nil { abierto = id }
            }
        }
        // One sheet at a time: the key waits until the one that asked for it is gone.
        .sheet(isPresented: $crea, onDismiss: { (clave, creada) = (creada, nil) }) { HojaCrear(modelo: modelo) { creada = $0 } }
    }

    @ViewBuilder private var acciones: some View {
        Button("Crear a mano") { crea = true }.buttonStyle(Pildora(pequena: true))
        Button("Emparejar un aparato") { empareja = true }.buttonStyle(Pildora(variante: .principal, pequena: true))
    }

    private var lista: some View {
        Pagina(titulo: "Dispositivos de todos") {
            if arriba, modelo.carga == .lista { acciones }
        } contenido: {
            SegunCarga(modelo: modelo) {
                if !arriba { HStack(spacing: 8) { acciones } }
                let activos = modelo.aparatos.filter(\.is_active), quietos = modelo.aparatos.filter { !$0.is_active }
                let dentro = activos.count { $0.connected == true }
                let vistos = (desactivados ? quietos : activos).filter { a in
                    busca.isEmpty || [a.name, a.tipo, modelo.duena(a) ?? ""].contains { $0.localizedStandardContains(busca) }
                }
                Text("Cada uno entra con su propia clave. Para añadir otro, empareja con un código; no hace falta copiar claves.").meta()
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 16).padding(.bottom, -14)
                if !activos.isEmpty {
                    // The connected ones first: only seven fit.
                    let orden = activos.filter { $0.connected == true } + activos.filter { $0.connected != true }
                    LineaAparatos(aparatos: orden.prefix(7).map { .init(id: $0.id, nombre: $0.name, tipo: $0.client_type, conectado: $0.connected == true) })
                }
                HStack(spacing: 12) {
                    Segmentado(titulo: "Qué aparatos", opciones: [
                        (false, "Activos \(activos.count) · \(dentro) \(dentro == 1 ? "conectado" : "conectados")"), (true, "Desactivados \(quietos.count)"),
                    ], elegida: desactivados) { desactivados = $0 }
                    Spacer(minLength: 0)
                    Caja(titulo: "Buscar aparatos", texto: $busca, ejemplo: "Buscar").frame(maxWidth: 210)
                }
                Grupo {
                    if vistos.isEmpty {
                        Text(!busca.isEmpty ? "Ninguno coincide." : desactivados ? "No hay ninguno desactivado." : "Todavía no hay ninguno.").meta().modifier(EnFila())
                    }
                    Filas(datos: vistos) { a in
                        FilaAbrir(titulo: a.name, detalle: [a.tipo, modelo.duena(a), a.reproduce].compactMap(\.self).joined(separator: " · "),
                                  derecha: Textos.conectado(a)) { abierto = a.id }
                    }
                }
                if link.puede("audit") { Plegable(titulo: "Actividad de herramientas") { RegistroHerramientas(modelo.pasarela) } }
            }
        }
    }
}

/// Read when it is unfolded, not before.
private struct RegistroHerramientas: View {
    @State private var registro: ActividadHerramientas

    init(_ p: Pasarela) { _registro = State(initialValue: ActividadHerramientas(p)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Grupo {
                if let filas = registro.filas {
                    if filas.isEmpty { Text("Todavía ningún agente ha usado una herramienta de un aparato.").meta().modifier(EnFila()) }
                    Filas(datos: filas) { f in
                        FilaAjuste(titulo: f.tool, detalle: f.donde) {
                            Text([f.resultado, f.ms.map { "\($0) ms" }, Textos.fechaGateway(f.at).map { TextosCasa.cuando($0) }].compactMap(\.self).joined(separator: " · "))
                                .font(Tipo.texto(14)).foregroundStyle(f.outcome == "ok" ? Color.huesoSuave : .error)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                } else if registro.fallo == nil { Text("Cargando…").meta().modifier(EnFila()) }
                if let f = registro.fallo { FraseFallo(texto: f).modifier(EnFila()) }
            }
            if registro.hayMas || registro.fallo != nil {
                Button(registro.fallo == nil ? "Ver más" : "Reintentar") { Task { await registro.leer() } }
                    .buttonStyle(Pildora(pequena: true, ocupado: registro.leyendo)).disabled(registro.leyendo)
            }
        }
        .task { await registro.leer() }
    }
}

// MARK: One device

private struct FichaDispositivo: View {
    let modelo: ModeloHogar
    let aparato: AparatoHogar
    @Binding var clave: ClaveNueva?
    let volver: () -> Void
    @State private var base: BorradorAparato
    @State private var b: BorradorAparato
    /// What only comes when it is read alone.
    @State private var detalle: AparatoHogar?
    @State private var perfiles: [PerfilAparato] = []
    @State private var guardando = false
    @State private var fallo: String?
    @State private var falloAcceso: String?
    /// The write of a tool, a family or a profile under way, by its row; and the one that failed.
    @State private var ajustando = false
    @State private var falloAjuste: (fila: String, texto: String)?
    @State private var saliendo = false
    @State private var saleAlGuardar = false
    @State private var rota = false
    @State private var borra = false

    init(modelo: ModeloHogar, aparato: AparatoHogar, clave: Binding<ClaveNueva?>, volver: @escaping () -> Void) {
        (self.modelo, self.aparato, _clave, self.volver) = (modelo, aparato, clave, volver)
        _base = State(initialValue: BorradorAparato(aparato))
        _b = State(initialValue: BorradorAparato(aparato))
    }

    @Environment(Navegacion.self) private var nav
    private var esteMac: Bool { aparato.id == modelo.yo?.device?.id }

    var body: some View {
        let cambios = b.cambios(desde: base), errores = b.errores(desde: base)
        Pagina(titulo: aparato.name, volver: ("Dispositivos de todos", { if cambios.isEmpty { volver() } else { saliendo = true } })) {
            VStack(alignment: .leading, spacing: 4) {
                Text("\(aparato.tipo) · \(Textos.conectado(aparato)) · Identificador \(aparato.id.count > 10 ? "\(aparato.id.prefix(4))…\(aparato.id.suffix(2))" : aparato.id)")
                    .help(aparato.id)
                if aparato.user_id != nil, aparato.user_id != modelo.yo?.user.id {
                    let quien = modelo.persona(aparato.user_id)?.display_name ?? "otra persona"
                    Text("Es de \(quien): lo que cambies aquí le cambia a \(quien).")
                }
            }
            .meta().fixedSize(horizontal: false, vertical: true).padding(.horizontal, 16).padding(.bottom, -14)
            Grupo {
                VStack(spacing: 0) {
                    CampoForma(titulo: "Nombre", texto: $b.nombre, error: errores[.nombre])
                    FilaForma(titulo: "Tipo", pista: "Solo cambia cómo se ve aquí.") {
                        SelectorPildora(titulo: "Tipo", opciones: [("", "Sin tipo")] + AparatoHogar.tipos.map { ($0.id, $0.nombre) }, elegida: b.tipo) { b.tipo = $0 }
                    }
                    FilaForma(titulo: "Sabe reproducir") {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(AparatoHogar.salidas, id: \.id) { s in
                                Casilla(titulo: s.nombre, marcada: b.salidas.contains(s.id)) { if $0 { b.salidas.insert(s.id) } else { b.salidas.remove(s.id) } }
                            }
                        }
                        .padding(.leading, -16)
                    }
                    FilaForma(titulo: "Agente por defecto", error: errores[.agente]) {
                        let lista = modelo.repartibles + (b.agente.isEmpty || modelo.repartibles.contains(b.agente) ? [] : [b.agente])
                        SelectorPildora(titulo: "Agente por defecto", opciones: [("", "El de OpenClaw")] + lista.map { ($0, $0) }, elegida: b.agente) { b.agente = $0 }
                    }
                    CampoForma(titulo: "Voz", texto: $b.voz, error: errores[.voz])
                }
                .padding(.vertical, 6)
                // A person's session does what that person may; only a device of the home is told apart.
                if aparato.user_id == nil {
                    Separador()
                    FilaInterruptor(titulo: "Controlar la casa", detalle: "Luces, persianas, tele y clima.", encendido: permiso(BorradorAparato.controlaCasa))
                        .disabled(!b.scopes.contains(BorradorAparato.controlaCasa) && !PermisosCodigo.puedeControlar(Set(modelo.yo?.permissions ?? [])))
                }
                Separador()
                FilaInterruptor(titulo: "Ofrece herramientas", detalle: "Los agentes pueden usar lo que este aparato sabe hacer.", encendido: permiso(BorradorAparato.ofreceHerramientas))
            }
            Plegable(titulo: "Conversación y voz") { avanzado(errores) }
            herramientas
            acceso
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !cambios.isEmpty {
                BarraCambios(fallo: fallo, guardando: guardando, puede: errores.isEmpty, descartar: { (b, fallo) = (base, nil) }, guardar: guardar)
            }
        }
        .onChange(of: aparato) { _, a in
            let nuevo = BorradorAparato(a)
            (b, base) = (b.sobre(nuevo, desde: base), nuevo)
        }
        .task {
            await releerDetalle()
        }
        .declaraSinGuardar(!cambios.isEmpty)
        .preguntaSinGuardar($saliendo, puede: errores.isEmpty, guardar: { saleAlGuardar = true; guardar() }, descartar: volver)
        .confirmationDialog("¿Rotar la clave de «\(aparato.name)»?", isPresented: $rota) {
            Button("Rotar la clave", role: .destructive, action: rotar)
            Button("Cancelar", role: .cancel) {}
        } message: { Text("La de ahora deja de valer y el aparato se desconecta hasta que le pongas la nueva.") }
        .sheet(isPresented: $borra) {
            HojaTexto(titulo: "¿Borrar «\(aparato.name)»?",
                      texto: "Se desconecta y se pierden sus ajustes. Para volver, tendrá que emparejarse otra vez. No se puede deshacer.",
                      etiqueta: "Escribe su nombre para confirmarlo", boton: "Borrar para siempre",
                      vale: { $0.trimmingCharacters(in: .whitespaces) == aparato.name.trimmingCharacters(in: .whitespaces) }) { _ in
                let f = await modelo.quitar(.deviceDelete, id: aparato.id, releer: [.aparatos, .familias]) { modelo.aparato(aparato.id) != nil }
                if f == nil { volver() }
                return f
            }
        }
    }

    private func permiso(_ s: String) -> Binding<Bool> {
        Binding { b.scopes.contains(s) } set: { if $0 { b.scopes.insert(s) } else { b.scopes.remove(s) } }
    }

    private func avanzado(_ errores: [BorradorAparato.Dato: String]) -> some View {
        Grupo {
            VStack(spacing: 0) {
                CampoForma(titulo: "Idioma al transcribir", texto: $b.idioma, error: errores[.idioma])
                CampoForma(titulo: "Qué cuenta como voz", texto: $b.umbral, pista: "De 0 a 1. Más alto, menos ruidos tomados por voz.", error: errores[.umbral])
                CampoForma(titulo: "Velocidad de la voz", texto: $b.velocidad, pista: "1 es la normal.", error: errores[.velocidad])
                CampoForma(titulo: "Segundos callado para cerrar la conversación", texto: $b.silencio, error: errores[.silencio])
                if aparato.user_id == nil {
                    CampoForma(titulo: "Agentes permitidos", texto: $b.permitidos, pista: "Separados por comas. Vacío, todos.")
                }
            }
            .padding(.vertical, 6)
            Separador()
            FilaInterruptor(titulo: "Fogar puede hablarle sin que pregunte", encendido: $b.push)
            Separador()
            FilaInterruptor(titulo: "Ve las herramientas que usa Fogar", encendido: $b.veHerramientas)
        }
    }

    /// Each one is saved by itself, at once: it is not part of the form.
    @ViewBuilder private var herramientas: some View {
        let suyas = detalle?.tools?.tools ?? []
        // A family of the home is only for a device of the home that offers tools.
        let familias = aparato.user_id == nil && aparato.scopes?.contains(BorradorAparato.ofreceHerramientas) == true ? modelo.familias : []
        if !suyas.isEmpty || !familias.isEmpty || !perfiles.isEmpty {
            Plegable(titulo: "Herramientas, familias y perfiles") {
                VStack(alignment: .leading, spacing: 18) {
                    if !suyas.isEmpty {
                        Grupo(pie: "Desactivada, ningún agente la usa.") {
                            Filas(datos: suyas) { t in
                                FilaInterruptor(titulo: t.name, detalle: t.confirm == true ? "Pide confirmación: Fogar no la ofrece a los agentes." : nil, fallo: motivo("h" + t.name),
                                                encendido: Binding { t.enabled != false } set: { si in
                                    ajustar("h" + t.name, .deviceToolSet, id: aparato.id, sub: t.name, ["enabled": si]) {
                                        detalle?.tools?.tools.first { $0.name == t.name }.map { $0.enabled != false } == si
                                    }
                                })
                            }
                        }
                    }
                    if !familias.isEmpty {
                        Grupo(titulo: "Familias del hogar", pie: "Cada una la ofrece un solo aparato.") {
                            ForEach(familias, id: \.family) { f in
                                if f.family != familias.first?.family { Separador() }
                                familia(f)
                            }
                        }
                    }
                    if !perfiles.isEmpty {
                        Grupo(titulo: "Perfiles", pie: "Solo en la conversación privada de esa persona el agente usa su perfil.") {
                            ForEach(perfiles) { p in
                                if p.id != perfiles.first?.id { Separador() }
                                perfil(p)
                            }
                        }
                    }
                }
                .disabled(ajustando)
            }
        }
    }

    private func familia(_ f: FamiliaHogar) -> some View {
        let mia = f.device_id == aparato.id
        let quien = f.device_id.map { modelo.aparato($0)?.name ?? "otro aparato" }
        return FilaAjuste(titulo: f.nombre, detalle: mia ? "La ofrece este aparato. Si la dejas libre, no la ofrece ninguno."
            : quien.map { "La ofrece «\($0)». Si se la das a este, la pierde." } ?? "Ningún aparato la ofrece ahora.", fallo: motivo("f" + f.family)) {
            Button(mia ? "Dejarla libre" : "Dársela a este") {
                let nuevo = mia ? nil : aparato.id
                ajustar("f" + f.family, .toolFamilySet, id: f.family, ["device_id": nuevo ?? NSNull() as Any]) {
                    modelo.familias.first { $0.family == f.family }?.device_id == nuevo
                }
            }
            .buttonStyle(Pildora(pequena: true)).accessibilityLabel(mia ? "Dejar libre \(f.nombre)" : "Dar \(f.nombre) a este aparato")
        }
    }

    private func perfil(_ p: PerfilAparato) -> some View {
        let nombre = p.label ?? p.id
        let gente = modelo.personas.filter { $0.is_active || $0.id == p.user?.id }.map { ($0.id, $0.display_name) }
        return FilaAjuste(titulo: "Perfil «\(nombre)»", detalle: p.present == false ? "El aparato ya no lo tiene." : nil, fallo: motivo("p" + p.id)) {
            HStack(spacing: 8) {
                SelectorPildora(titulo: "De quién es el perfil \(nombre)", opciones: [("", "Sin enlazar")] + gente, vacio: p.user?.name ?? "Otra persona", elegida: p.user?.id ?? "") { id in
                    guard id != p.user?.id ?? "" else { return }
                    ajustar("p" + p.id, .deviceProfileSet, id: aparato.id, sub: p.id, ["user_id": id.isEmpty ? NSNull() : id as Any]) {
                        perfiles.first { $0.id == p.id }.map { $0.user?.id ?? "" } == id
                    }
                }
                if p.present == false {
                    Button("Quitar") {
                        ajustar("p" + p.id, .deviceProfileDelete, id: aparato.id, sub: p.id, nil) { !perfiles.contains { $0.id == p.id } }
                    }
                    .buttonStyle(Pildora(pequena: true)).accessibilityLabel("Quitar el perfil \(nombre)")
                }
            }
        }
    }

    private func motivo(_ fila: String) -> String? { falloAjuste.flatMap { $0.fila == fila ? $0.texto : nil } }

    private func releerDetalle() async {
        if let d = try? await modelo.pasarela.leer(AparatoHogar.self, .device, id: aparato.id) { detalle = d }
        if let p = try? await modelo.pasarela.leer([PerfilAparato].self, .deviceProfiles, id: aparato.id) { perfiles = p }
    }

    /// The controls show what is saved, so they move when the gateway has it. `hecho`: whether what
    /// was read again is what was asked, for when there was no answer.
    private func ajustar(_ fila: String, _ op: WireGatewayOp, id: String, sub: String? = nil, _ cuerpo: sending [String: Any]?, hecho: @escaping () -> Bool) {
        guard !ajustando else { return }
        (ajustando, falloAjuste) = (true, nil)
        Task { [cuerpo] in
            let f = await modelo.escribir(op, id: id, sub: sub, cuerpo: cuerpo, releer: [.familias])
            await releerDetalle()
            if let f, !hecho() { falloAjuste = (fila, Textos.motivoGente(f)) }
            ajustando = false
        }
    }

    @ViewBuilder private var acceso: some View {
        Grupo(titulo: "Acceso") {
            if !esteMac {
                FilaAjuste(titulo: "Rotar la clave", detalle: "La de ahora deja de valer y se enseña una nueva, una sola vez.") {
                    Button("Rotar…") { rota = true }.buttonStyle(Pildora(pequena: true, ocupado: guardando)).disabled(guardando)
                }
                Separador()
                FilaAjuste(titulo: aparato.is_active ? "Desactivar" : "Activar",
                           detalle: aparato.is_active ? "No podrá entrar. Conserva sus ajustes y su clave." : "Vuelve a entrar con su clave de siempre.") {
                    Button(aparato.is_active ? "Desactivar" : "Activar", action: activar).buttonStyle(Pildora(pequena: true)).disabled(guardando)
                }
                Separador()
                FilaAjuste(titulo: "Borrar", detalle: "Tendrá que emparejarse otra vez.") {
                    Button("Borrar…") { borra = true }.buttonStyle(Pildora(pequena: true)).disabled(guardando).accessibilityLabel("Borrar \(aparato.name)")
                }
            } else {
                // The agent holds this one's key: taken away from here, it would be left without it.
                FilaAjuste(titulo: "Es este Mac", detalle: "Para salir de él, cierra la sesión en Cuenta.") {
                    Button("Ir a Cuenta") { nav.abrirAjustes(.cuenta) }.buttonStyle(Pildora(pequena: true))
                }
            }
            if let falloAcceso { Separador(); FraseFallo(texto: falloAcceso).modifier(EnFila()) }
        }
    }

    private func guardar() {
        guard !guardando, b.errores(desde: base).isEmpty else { return }
        (guardando, fallo) = (true, nil)
        let enviado = b, viejo = base, cuerpo = b.cambios(desde: base)
        Task {
            let f = await modelo.escribir(.deviceUpdate, id: aparato.id, cuerpo: cuerpo, releer: [.aparatos])
            guardando = false
            let leido = BorradorAparato(modelo.aparato(aparato.id) ?? aparato)
            if f == nil || f == .sinRespuesta && enviado.cambios(desde: leido).isEmpty {
                let nuevo = enviado.sobre(leido, desde: viejo)
                (b, base) = (b == enviado ? nuevo : b.sobre(nuevo, desde: enviado), nuevo)
                AccessibilityNotification.Announcement("Guardado").post()
                if saleAlGuardar { volver() }
            } else { fallo = f.map(Textos.motivoGente) }
            saleAlGuardar = false
        }
    }

    private func activar() {
        (guardando, falloAcceso) = (true, nil)
        let activa = !aparato.is_active
        Task {
            let f = await modelo.escribir(.deviceUpdate, id: aparato.id, cuerpo: ["is_active": activa], releer: [.aparatos])
            falloAcceso = modelo.aparato(aparato.id)?.is_active == activa ? nil : f.map(Textos.motivoGente)
            guardando = false
        }
    }

    private func rotar() {
        (guardando, falloAcceso) = (true, nil)
        Task {
            switch await modelo.rotar(aparato) {
            case .success(let c): clave = c
            case .failure(let f): falloAcceso = f.texto
            }
            guardando = false
        }
    }
}

// MARK: A new one

/// Without a code: the device gets its key by hand.
private struct HojaCrear: View {
    let modelo: ModeloHogar
    let lista: (ClaveNueva) -> Void
    @State private var nombre = ""
    @State private var tipo = ""
    @State private var fallo: String?
    @State private var trabajando = false
    @Environment(\.dismiss) private var cerrar

    var body: some View {
        let limpio = nombre.trimmingCharacters(in: .whitespacesAndNewlines)
        Hoja(titulo: "Crear un aparato a mano", texto: "Para uno que no sabe pedir un código. Al crearlo verás su clave una sola vez.", fallo: fallo) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Nombre").font(Tipo.etiqueta).foregroundStyle(Color.hueso).accessibilityHidden(true)
                Caja(titulo: "Nombre", texto: $nombre, alAceptar: crear)
            }
            HStack(spacing: 12) {
                Text("Tipo").font(Tipo.etiqueta).foregroundStyle(Color.hueso).accessibilityHidden(true)
                SelectorPildora(titulo: "Tipo", opciones: [("", "Sin tipo")] + AparatoHogar.tipos.map { ($0.id, $0.nombre) }, elegida: tipo) { tipo = $0 }
            }
        } botones: {
            Button("Cancelar", role: .cancel) { cerrar() }.buttonStyle(Pildora(pequena: true)).keyboardShortcut(.cancelAction).disabled(trabajando)
            Button("Crear", action: crear).buttonStyle(Pildora(variante: .principal, pequena: true, ocupado: trabajando))
                .disabled(trabajando || !(1...200).contains(limpio.count))
        }
        .interactiveDismissDisabled(trabajando)
    }

    private func crear() {
        let limpio = nombre.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trabajando, (1...200).contains(limpio.count) else { return }
        (trabajando, fallo) = (true, nil)
        Task {
            switch await modelo.crearAparato(nombre: limpio, tipo: tipo) {
            case .success(let c): lista(c); cerrar()
            case .failure(let f): fallo = f.texto
            }
            trabajando = false
        }
    }
}

/// The six digits, what they will give, and the wait for the device.
private struct HojaEmparejar: View {
    let mios: Set<String>
    let usado: (String?) async -> Void
    @State private var m: ModeloCodigo
    @Environment(\.dismiss) private var cerrar
    @Environment(\.accessibilityReduceMotion) private var reduce

    init(_ p: Pasarela, mios: Set<String>, usado: @escaping (String?) async -> Void) {
        (self.mios, self.usado) = (mios, usado)
        _m = State(initialValue: ModeloCodigo(p))
    }

    var body: some View {
        Hoja(titulo: "Emparejar un aparato", texto: texto) {
            switch m.estado {
            case .abriendo, .abierto:
                Text(m.codigo.map { "\($0.prefix(3)) \($0.dropFirst(3))" } ?? "··· ···")
                    .font(Tipo.titular(38)).monospacedDigit().foregroundStyle(m.codigo == nil ? Color.huesoTenue : .hueso)
                    .frame(maxWidth: .infinity).padding(.vertical, 6)
                    .accessibilityLabel(m.codigo.map { "Código: \($0.map(String.init).joined(separator: " "))" } ?? "Pidiendo el código")
                Grupo {
                    interruptor("Puede ver el estado del hogar", \.verHogar, PermisosCodigo.puedeVerHogar(mios) && !m.permisos.puente)
                    Separador()
                    interruptor("Puede controlar la casa", \.controlar, PermisosCodigo.puedeControlar(mios))
                    Separador()
                    interruptor("Ofrece herramientas a los agentes", \.herramientas, !m.permisos.puente)
                    Separador()
                    interruptor("Es el puente de Home Assistant", \.puente, PermisosCodigo.puedePuente(mios))
                }
                if m.estado == .abierto {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text("Esperando al aparato… Caduca en \(Textos.reloj(m.quedan())). Vale una sola vez.").monospacedDigit()
                    }
                    .font(Tipo.meta).foregroundStyle(Color.huesoSuave)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.updatesFrequently)
                } else { Text("Pidiendo un código…").meta() }
            default: EmptyView()
            }
        } botones: {
            switch m.estado {
            case .abriendo, .abierto:
                Button("Anular el código", role: .cancel) { cerrar() }.buttonStyle(Pildora(pequena: true)).keyboardShortcut(.cancelAction)
            case .usado(let id, _):
                Button("Listo") { Task { await usado(id) }; cerrar() }.buttonStyle(Pildora(variante: .principal, pequena: true)).keyboardShortcut(.defaultAction)
            case .lleno:
                boton("Cerrar") { cerrar() }.keyboardShortcut(.cancelAction)
                Button("Anular los abiertos") { Task { await m.anularAbiertos() } }.buttonStyle(Pildora(variante: .principal, pequena: true))
            case .caducado, .quemado, .anulado, .fallo:
                boton("Cerrar") { cerrar() }.keyboardShortcut(.cancelAction)
                Button("Otro código") { Task { await m.abrir() } }.buttonStyle(Pildora(variante: .principal, pequena: true))
            }
        }
        .modifier(MiraCodigo(m: m))
        .vigilaVisibilidad() // The sheet is a window of its own.
        .onAppear { Task { await m.abrir() } }
        // Not in a `.task`: it has to end even though the sheet is gone.
        .onDisappear { Task { await m.cerrar() } }
        .onChange(of: m.estado) { _, e in
            if e != .abierto, e != .abriendo { AccessibilityNotification.Announcement(texto).post() }
        }
        .animation(reduce ? nil : .easeOut(duration: Medida.base), value: m.estado)
    }

    private func boton(_ t: String, _ f: @escaping () -> Void) -> some View { Button(t, action: f).buttonStyle(Pildora(pequena: true)) }

    private func interruptor(_ titulo: String, _ k: WritableKeyPath<PermisosCodigo, Bool>, _ puede: Bool) -> some View {
        FilaInterruptor(titulo: titulo, encendido: Binding { m.permisos[keyPath: k] || k == \.verHogar && m.permisos.puente } set: { v in
            var p = m.permisos
            p[keyPath: k] = v
            Task { await m.cambiar(p) }
        })
        .disabled(!puede)
    }

    private var texto: String {
        switch m.estado {
        case .abriendo, .abierto: "Escribe este código en el aparato nuevo, o díselo en voz alta."
        case .usado(_, let n): "«\(n)» ya está dentro. Puedes ponerle nombre y elegir su voz en su ficha."
        case .caducado: "El código ha caducado sin que ningún aparato lo usara."
        case .quemado: "Alguien falló el código varias veces y se anularon todos los abiertos. Si no has sido tú, mira en el servidor de dónde vino."
        case .anulado: "El código se ha anulado."
        case .lleno: "Ya hay varios códigos esperando y no caben más. Anúlalos para pedir otro."
        case .fallo(let por): por
        }
    }
}

/// Looks for the device only while the sheet's window can be seen.
private struct MiraCodigo: ViewModifier {
    let m: ModeloCodigo
    @Environment(\.ventanaVisible) private var visible
    func body(content: Content) -> some View {
        content.task(id: "\(visible) \(m.estado == .abierto)") { if visible { await m.vigilar() } }
    }
}
