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
    /// A key is changing: the new one is on its way, and only comes once.
    @State private var rotando = false
    @State private var clave: ClaveNueva?
    @State private var creada: ClaveNueva?

    init(_ p: Pasarela) {
        _modelo = State(initialValue: ModeloHogar(p, esencial: [.yo, .aparatos], extra: [.personas, .roles, .agentes, .familias]))
    }

    var body: some View {
        Group {
            if let abierto {
                if let a = modelo.aparato(abierto) { FichaDispositivo(modelo: modelo, aparato: a, clave: $clave, rotando: $rotando) { otro in
                    // What this one had under way may end with another already open.
                    if self.abierto == abierto { self.abierto = otro }
                }.id(abierto) } else {
                    Pagina(titulo: "Dispositivos de todos", volver: ("Dispositivos de todos", { self.abierto = nil })) {
                        Grupo { FilaAjuste(titulo: "Ese dispositivo ya no está") {} }
                    }
                }
            } else { lista }
        }
        .modifier(SitioAcciones(caben: 900, arriba: $arriba))
        .carga(modelo, link)
        // Here, so that no change of page takes the key away before it is copied.
        .sheet(item: $clave) { HojaClave(clave: $0) }
        .declaraSinGuardar(rotando || crea || clave != nil || creada != nil, cambiaClave: rotando)
        .sheet(isPresented: $empareja, onDismiss: { Task { await modelo.releer([.aparatos]) } }) {
            HojaEmparejar(modelo.pasarela, alcance: modelo.alcance) { id in
                await modelo.releer([.aparatos])
                if let id, modelo.aparato(id) != nil { abierto = id }
            }
        }
        // One sheet at a time: the key waits until the one that asked for it is gone.
        .sheet(isPresented: $crea, onDismiss: { (clave, creada) = (creada, nil) }) { HojaCrear(modelo: modelo) { creada = $0 } }
    }

    @ViewBuilder private var acciones: some View {
        Button("Crear a mano") { crea = true }.buttonStyle(Pildora(pequena: true))
        Button("Emparejar un dispositivo") { empareja = true }.buttonStyle(Pildora(variante: .principal, pequena: true))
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
                Text("Cada uno entra con su propia clave. Para añadir otro, empareja con un código; no hace falta copiar claves.").entrada()
                if !activos.isEmpty {
                    // The connected ones first: only seven fit.
                    let orden = activos.filter { $0.connected == true } + activos.filter { $0.connected != true }
                    LineaAparatos(aparatos: orden.prefix(7).map { .init(id: $0.id, nombre: $0.name, tipo: $0.client_type, conectado: $0.connected == true) })
                }
                HStack(spacing: 12) {
                    Segmentado(titulo: "Qué dispositivos", opciones: [
                        (false, "Activos \(activos.count) · \(dentro) \(dentro == 1 ? "conectado" : "conectados")"), (true, "Desactivados \(quietos.count)"),
                    ], elegida: desactivados) { desactivados = $0 }
                    Spacer(minLength: 0)
                    Caja(titulo: "Buscar dispositivos", texto: $busca, ejemplo: "Buscar").frame(maxWidth: 210)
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
                    if filas.isEmpty { Text("Todavía ningún agente ha usado una herramienta de un dispositivo.").meta().modifier(EnFila()) }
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
    @Binding var rotando: Bool
    /// To another device, or back to the list.
    let salir: (String?) -> Void
    @State private var base: BorradorAparato
    @State private var b: BorradorAparato
    /// What only comes when it is read alone.
    @State private var detalle: AparatoHogar?
    @State private var perfiles: [PerfilAparato] = []
    @State private var sinDetalle = false
    @State private var guardando = false
    @State private var fallo: String?
    @State private var falloAcceso: String?
    /// The write of a tool, a family or a profile under way, by its row; and the one that failed.
    @State private var ajustando = false
    @State private var falloAjuste: (fila: String, texto: String)?
    @State private var saliendo = false
    @State private var destino: String?
    @State private var saleAlGuardar = false
    @State private var rota = false
    @State private var borra = false
    @State private var desactiva = false

    init(modelo: ModeloHogar, aparato: AparatoHogar, clave: Binding<ClaveNueva?>, rotando: Binding<Bool>, salir: @escaping (String?) -> Void) {
        (self.modelo, self.aparato, _clave, _rotando, self.salir) = (modelo, aparato, clave, rotando, salir)
        _base = State(initialValue: BorradorAparato(aparato))
        _b = State(initialValue: BorradorAparato(aparato))
    }

    @Environment(Navegacion.self) private var nav
    @Environment(AgentLink.self) private var link
    private var esteMac: Bool { aparato.id == modelo.yo?.device?.id }
    private var dueno: Persona? { modelo.soloSuyo(aparato) }

    /// Asks first when something is not saved.
    private func ir(_ otro: String?) {
        destino = otro
        if b.cambios(desde: base).isEmpty { salir(otro) } else { saliendo = true }
    }

    var body: some View {
        let cambios = b.cambios(desde: base), errores = b.errores(desde: base)
        Pagina(titulo: aparato.name, volver: ("Dispositivos de todos", { ir(nil) })) {
            LineaAparatos(aparatos: [.init(id: aparato.id, nombre: aparato.name, tipo: aparato.client_type, conectado: aparato.connected == true)], conNombres: false)
            VStack(alignment: .leading, spacing: 4) {
                Text("\(aparato.tipo) · \(modelo.duena(aparato) ?? "del hogar") · \(Textos.conectado(aparato))")
                Text(Textos.origen(aparato, fresca: modelo.sinLeer[.aparatos] == nil))
                if let sabe = aparato.capabilities, !sabe.isEmpty { Text("Sabe: \(sabe.joined(separator: ", "))") }
                if let dueno {
                    Text("Es de \(dueno.display_name), que tiene el control total: solo lo puede cambiar \(dueno.display_name).")
                } else if aparato.user_id != nil, aparato.user_id != modelo.yo?.user.id {
                    let quien = modelo.persona(aparato.user_id)?.display_name ?? "otra persona"
                    Text("Es de \(quien): lo que cambies aquí le cambia a \(quien).")
                }
            }
            .entrada()
            Grupo {
                VStack(spacing: 0) {
                    CampoForma(titulo: "Nombre", texto: $b.nombre, error: errores[.nombre])
                    FilaForma(titulo: "Tipo", pista: pistaTipo) {
                        SelectorPildora(titulo: "Tipo", opciones: [("", "Sin tipo")] + AparatoHogar.tipos.map { ($0.id, $0.nombre) }, elegida: b.tipo) { b.elige(tipo: $0, delHogar: aparato.user_id == nil) }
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
                    let no = b.scopes.contains(BorradorAparato.controlaCasa) ? nil : PermisosCodigo.porque(modelo.alcance, PermisosCodigo.puedeControlar)
                    Separador()
                    FilaInterruptor(titulo: "Controlar la casa", detalle: no ?? "Luces, persianas, tele y clima.", encendido: permiso(BorradorAparato.controlaCasa))
                        .disabled(no != nil)
                }
                let noLoPidio = aparato.user_id != nil && !base.scopes.contains(BorradorAparato.ofreceHerramientas)
                Separador()
                FilaInterruptor(titulo: "Ofrece herramientas", detalle: noLoPidio ? "En el de una persona, lo pide el propio dispositivo al entrar." : "Los agentes pueden usar lo que este dispositivo sabe hacer.",
                                encendido: permiso(BorradorAparato.ofreceHerramientas))
                    .disabled(noLoPidio)
            }
            .disabled(dueno != nil)
            Plegable(titulo: "Conversación y voz") { avanzado(errores).disabled(dueno != nil) }
            herramientas
            if dueno == nil { acceso }
        }
        .barraGuardar(!cambios.isEmpty, puede: errores.isEmpty, guardando: guardando, fallo: fallo, aviso: aviso, guardar: guardar, descartar: { (b, fallo) = (base, nil) })
        .onChange(of: aparato) { _, a in
            let nuevo = BorradorAparato(a)
            (b, base) = (b.sobre(nuevo, desde: base), nuevo)
        }
        .task(id: link.state.status?.phase) { await releerDetalle() }
        .declaraSinGuardar(!cambios.isEmpty)
        .preguntaSinGuardar($saliendo, puede: errores.isEmpty, guardar: { saleAlGuardar = true; guardar() }, descartar: { salir(destino) })
        .confirmationDialog("¿Cambiar la clave de «\(aparato.name)»?", isPresented: $rota) {
            Button("Cambiar la clave", role: .destructive, action: rotar)
            Button("Cancelar", role: .cancel) {}
        } message: { Text("La de ahora deja de valer y el dispositivo se desconecta hasta que le pongas la nueva.") }
        .confirmationDialog("¿Desactivar «\(aparato.name)»?", isPresented: $desactiva) {
            Button("Desactivar", role: .destructive, action: activar)
            Button("Cancelar", role: .cancel) {}
        } message: { Text("Se desconecta ya y no podrá entrar hasta que lo actives. Conserva sus ajustes y su clave.") }
        .confirmationDialog("¿Quitar «\(aparato.name)»?", isPresented: $borra) {
            Button("Quitar", role: .destructive, action: quitar)
            Button("Cancelar", role: .cancel) {}
        } message: { Text(Textos.quitarDispositivo) }
    }

    private var pistaTipo: String? {
        guard aparato.user_id == nil else { return "Solo cambia cómo se ve aquí." }
        return base.conectaLaCasa ? "Si deja de ser Home Assistant, pierde la conexión con la casa."
            : b.tipo == "screen" ? "Una pantalla ofrece herramientas, si no lo apagas abajo." : "Cambia cómo se ve aquí. «Pantalla» enciende además «Ofrece herramientas»."
    }

    private var aviso: String? {
        aparato.user_id == nil && b.pierdeLaCasa(desde: base)
            ? "«\(aparato.name)» pierde la conexión con la casa. Volver a elegir «Home Assistant» no se la devuelve: habría que emparejarlo otra vez." : nil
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
            Separador()
            FilaDato(titulo: "Identificador", valor: aparato.id)
        }
    }

    /// Each one is saved by itself, at once: it is not part of the form.
    @ViewBuilder private var herramientas: some View {
        // A family of the home is only for a device of the home that offers tools.
        let familias = aparato.user_id == nil && aparato.scopes?.contains(BorradorAparato.ofreceHerramientas) == true ? modelo.familias : []
        if sinDetalle {
            Grupo { Reintento(texto: "No se han podido leer sus herramientas y perfiles.") { await releerDetalle() }.modifier(EnFila()) }
        }
        Group {
            if let suyas = detalle?.tools {
                Grupo(titulo: "Herramientas para los agentes", pie: suyas.tools.isEmpty ? nil : "Desactivada, ningún agente la usa.") {
                    FilaAjuste(titulo: suyas.family.map { "Familia «\(FamiliaHogar.nombre($0))»" } ?? "Sin familia", fuerte: true) {
                        Estado(tono: suyas.online == true ? .ok : .off, texto: suyas.online == true ? "Conectada" : "Desconectada").font(Tipo.texto(14)).foregroundStyle(Color.huesoSuave)
                    }
                    if !suyas.tools.isEmpty { Separador() }
                    Filas(datos: suyas.tools, fila: herramienta)
                }
                .disabled(dueno != nil)
            }
            if !familias.isEmpty {
                Grupo(titulo: "Familias del hogar", pie: "Cada una la ofrece a los agentes un solo dispositivo del hogar. Al dársela a otro, sus herramientas empiezan activadas.") {
                    ForEach(familias, id: \.family) { f in
                        if f.family != familias.first?.family { Separador() }
                        familia(f)
                    }
                }
            }
            if !perfiles.isEmpty, dueno == nil {
                Grupo(titulo: "Perfiles personales", pie: "Cada perfil es de una persona. Solo en su conversación privada el agente usa su perfil.") {
                    ForEach(perfiles) { p in
                        if p.id != perfiles.first?.id { Separador() }
                        perfil(p)
                    }
                }
            }
        }
        .disabled(ajustando)
    }

    @ViewBuilder private func herramienta(_ t: AparatoHogar.Herramientas.Una) -> some View {
        // Whatever is saved for it, it is never offered: no switch that says otherwise.
        if t.confirm == true {
            FilaAjuste(titulo: t.name, detalle: "Pide confirmación, y Fogar no ofrece a los agentes las que la piden.") {
                Text("No se ofrece").font(Tipo.texto(14)).foregroundStyle(Color.huesoSuave)
            }
        } else {
            FilaInterruptor(titulo: t.name, fallo: motivo("h" + t.name), encendido: Binding { t.enabled != false } set: { si in
                ajustar("h" + t.name, .deviceToolSet, id: aparato.id, sub: t.name, ["enabled": si]) {
                    detalle?.tools?.tools.first { $0.name == t.name }.map { $0.enabled != false } == si
                }
            })
        }
    }

    private func familia(_ f: FamiliaHogar) -> some View {
        let mia = f.device_id == aparato.id
        return FilaAjuste(titulo: f.nombre, detalle: modelo.quienOfrece(f, desde: aparato), fallo: motivo("f" + f.family)) {
            HStack(spacing: 8) {
                if let otro = f.device_id, !mia, modelo.aparato(otro) != nil {
                    Button("Verlo") { ir(otro) }.buttonStyle(Pildora(pequena: true)).accessibilityLabel("Ver el dispositivo que ofrece \(f.nombre)")
                }
                // Also when it was only the first to offer it: chosen, it stays.
                if !mia || f.assigned == false { asignar(f, mia ? "Fijarla aquí" : "Dársela a este", a: aparato.id, dicho: mia ? "Fijar \(f.nombre) en este dispositivo" : "Dar \(f.nombre) a este dispositivo") }
                if mia { asignar(f, "Dejarla libre", a: nil, dicho: "Dejar libre \(f.nombre)") }
            }
        }
    }

    private func asignar(_ f: FamiliaHogar, _ titulo: String, a nuevo: String?, dicho: String) -> some View {
        Button(titulo) {
            ajustar("f" + f.family, .toolFamilySet, id: f.family, ["device_id": nuevo ?? NSNull() as Any]) {
                modelo.familias.first { $0.family == f.family }.map { $0.device_id == nuevo && (nuevo == nil || $0.assigned != false) } == true
            }
        }
        .buttonStyle(Pildora(pequena: true)).accessibilityLabel(dicho)
    }

    private func perfil(_ p: PerfilAparato) -> some View {
        let nombre = p.label ?? p.id
        let gente = modelo.personas.filter { $0.is_active || $0.id == p.user?.id }.map { ($0.id, $0.display_name) }
        return FilaAjuste(titulo: nombre, detalle: p.present == false ? "\(p.id) · El dispositivo ya no lo tiene." : p.id, fallo: motivo("p" + p.id)) {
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

    /// Whether both could be read; what this account or this Fogar does not have counts as read.
    @discardableResult
    private func releerDetalle() async -> Bool {
        var fallos: [FalloPasarela] = []
        do throws(FalloPasarela) { detalle = try await modelo.pasarela.leer(AparatoHogar.self, .device, id: aparato.id) } catch { fallos.append(error) }
        do throws(FalloPasarela) { perfiles = try await modelo.pasarela.leer([PerfilAparato].self, .deviceProfiles, id: aparato.id) } catch { fallos.append(error) }
        let leido = fallos.allSatisfy { if case .rechazado(403, _) = $0 { true } else if case .rechazado(404, _) = $0 { true } else { false } }
        if !Task.isCancelled { sinDetalle = !leido }
        return leido
    }

    /// The controls show what is saved, so they move when the gateway has it. `hecho`: whether what
    /// was read again is what was asked, for when there was no answer.
    private func ajustar(_ fila: String, _ op: WireGatewayOp, id: String, sub: String? = nil, _ cuerpo: sending [String: Any]?, hecho: @escaping () -> Bool) {
        guard !ajustando else { return }
        (ajustando, falloAjuste) = (true, nil)
        Task { [cuerpo] in
            let f = await modelo.escribir(op, id: id, sub: sub, cuerpo: cuerpo, releer: [.familias])
            let leido = await releerDetalle()
            if let f, !hecho() { falloAjuste = (fila, modelo.motivo(f, leido: leido)) }
            ajustando = false
        }
    }

    @ViewBuilder private var acceso: some View {
        Grupo(titulo: "Acceso") {
            if !esteMac {
                if modelo.alcance?.cambiaClave(aparato) == true {
                    FilaAjuste(titulo: "Cambiar la clave", detalle: "La de ahora deja de valer y se enseña una nueva, una sola vez.") {
                        Button("Cambiar…") { rota = true }.buttonStyle(Pildora(pequena: true, ocupado: guardando)).disabled(guardando)
                    }
                    Separador()
                }
                FilaAjuste(titulo: aparato.is_active ? "Desactivar" : "Activar",
                           detalle: aparato.is_active ? "No podrá entrar. Conserva sus ajustes y su clave." : "Vuelve a entrar con su clave de siempre.") {
                    Button(aparato.is_active ? "Desactivar…" : "Activar") { if aparato.is_active { desactiva = true } else { activar() } }.buttonStyle(Pildora(pequena: true)).disabled(guardando)
                }
                Separador()
                FilaAjuste(titulo: "Quitar", detalle: "Se pierden sus ajustes y tendrá que entrar o emparejarse otra vez.") {
                    Button("Quitar…") { borra = true }.buttonStyle(Pildora(pequena: true)).disabled(guardando).accessibilityLabel("Quitar \(aparato.name)")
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
            if f == nil || f?.incierta == true && enviado.cambios(desde: leido).isEmpty {
                let nuevo = enviado.sobre(leido, desde: viejo)
                (b, base) = (b == enviado ? nuevo : b.sobre(nuevo, desde: enviado), nuevo)
                AccessibilityNotification.Announcement("Guardado").post()
                if saleAlGuardar { salir(destino) }
            } else { fallo = f.map(modelo.motivo) }
            saleAlGuardar = false
        }
    }

    private func activar() {
        (guardando, falloAcceso) = (true, nil)
        let activa = !aparato.is_active
        Task {
            let f = await modelo.escribir(.deviceUpdate, id: aparato.id, cuerpo: ["is_active": activa], releer: [.aparatos])
            falloAcceso = modelo.aparato(aparato.id)?.is_active == activa ? nil : f.map(modelo.motivo)
            guardando = false
        }
    }

    private func quitar() {
        (guardando, falloAcceso) = (true, nil)
        Task {
            falloAcceso = await modelo.quitar(.deviceDelete, id: aparato.id, releer: [.aparatos, .familias]) { modelo.aparato(aparato.id) != nil }
            guardando = false
            if falloAcceso == nil { salir(nil) }
        }
    }

    private func rotar() {
        (guardando, rotando, falloAcceso) = (true, true, nil)
        Task {
            switch await modelo.rotar(aparato) {
            case .success(let c): clave = c
            case .failure(let f):
                falloAcceso = f.texto
                nav.quedarse() // it has to be read: the old key may no longer work
            }
            (guardando, rotando) = (false, false)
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
        Hoja(titulo: "Crear un dispositivo a mano", texto: "Para uno que no sabe pedir un código. Al crearlo verás su clave una sola vez.", fallo: fallo) {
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
    let alcance: Alcance?
    let usado: (String?) async -> Void
    @State private var m: ModeloCodigo
    @Environment(\.dismiss) private var cerrar
    @Environment(\.accessibilityReduceMotion) private var reduce

    init(_ p: Pasarela, alcance: Alcance?, usado: @escaping (String?) async -> Void) {
        (self.alcance, self.usado) = (alcance, usado)
        _m = State(initialValue: ModeloCodigo(p))
    }

    var body: some View {
        Hoja(titulo: "Emparejar un dispositivo", texto: texto) {
            switch m.estado {
            case .abriendo, .abierto:
                Text(m.codigo.map { "\($0.prefix(3)) \($0.dropFirst(3))" } ?? "··· ···")
                    .font(Tipo.titular(38)).monospacedDigit().foregroundStyle(m.codigo == nil ? Color.huesoTenue : .hueso)
                    .frame(maxWidth: .infinity).padding(.vertical, 6)
                    .accessibilityLabel(m.codigo.map { "Código: \($0.map(String.init).joined(separator: " "))" } ?? (m.anulando ? "Anulando el código" : "Pidiendo el código"))
                Grupo {
                    interruptor("Puede ver el estado del hogar", \.verHogar, m.permisos.puente ? "Home Assistant siempre lo ve." : porque(PermisosCodigo.puedeVerHogar))
                    Separador()
                    interruptor("Puede controlar la casa", \.controlar, porque(PermisosCodigo.puedeControlar))
                    Separador()
                    interruptor("Ofrece herramientas a los agentes", \.herramientas, m.permisos.puente ? "Home Assistant no las ofrece." : nil)
                    Separador()
                    interruptor("Conecta la casa: es Home Assistant", \.puente, porque(PermisosCodigo.puedePuente))
                }
                if m.estado == .abierto {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text("Esperando al dispositivo… Caduca en \(Textos.reloj(m.quedan())). Vale una sola vez.").monospacedDigit()
                    }
                    .font(Tipo.meta).foregroundStyle(Color.huesoSuave)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.updatesFrequently)
                } else { Text(m.anulando ? "Anulando el código…" : "Pidiendo un código…").meta() }
            default: EmptyView()
            }
        } botones: {
            switch m.estado {
            case .abriendo, .abierto:
                Button("Anular el código", role: .cancel) {
                    Task {
                        await m.cerrar()
                        if m.estado == .anulado { cerrar() } // if not, it says why
                    }
                }
                .disabled(m.anulando).buttonStyle(Pildora(pequena: true)).keyboardShortcut(.cancelAction)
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

    private func porque(_ puede: (Alcance) -> Bool) -> String? { PermisosCodigo.porque(alcance, puede) }

    /// `no`: why it is switched off.
    private func interruptor(_ titulo: String, _ k: WritableKeyPath<PermisosCodigo, Bool>, _ no: String?) -> some View {
        FilaInterruptor(titulo: titulo, detalle: no, encendido: Binding { m.permisos[keyPath: k] || k == \.verHogar && m.permisos.puente } set: { v in
            var p = m.permisos
            p[keyPath: k] = v
            Task { await m.cambiar(p) }
        })
        .disabled(no != nil || m.anulando)
    }

    private var texto: String {
        switch m.estado {
        case .abriendo, .abierto: "Escribe este código en el dispositivo nuevo, o díselo en voz alta."
        case .usado(_, let n): "«\(n)» ya está dentro. Puedes ponerle nombre y elegir su voz en su ficha."
        case .caducado: "El código ha caducado sin que ningún dispositivo lo usara."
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
