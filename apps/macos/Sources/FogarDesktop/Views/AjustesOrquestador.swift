import AppKit
import FogarWire
import SwiftUI

/// Orquestador: OpenClaw, where each agent runs, how closed they are, and the Fogar plugin.
struct AjustesOrquestador: View {
    @Environment(AgentLink.self) private var link
    @Environment(Conversacion.self) private var conv
    @Environment(\.ventanaVisible) private var visible
    @State private var orq: Orquestador?
    @State private var pregunta: Pregunta?
    @State private var rechazo: WireActionRefusal?
    @State private var copiado: String?

    private enum Pregunta: Equatable { case reconectar, aislar, instalar(String) }

    var body: some View {
        let _ = cuerpo("AjustesOrquestador")
        Pagina(titulo: "Orquestador") {
            Text("El orquestador es el programa que piensa las respuestas. Aquí es OpenClaw; el plugin Fogar le da las herramientas de tus dispositivos.").entrada()
            if let orq {
                dibujo(orq)
                conexion(orq)
                agentes(orq)
                aislamiento(orq)
                plugin(orq)
            }
        }
        .modifier(VigilaCasa(rechazo: $rechazo))
        .task {
            let o = Orquestador(link.pasarela)
            orq = o
            await o.cargar()
        }
        // Back from an outage: what failed is read again by itself.
        .onChange(of: conectado) { _, si in if si { Task { await orq?.cargar() } } }
        .task(id: visible && orq?.plugin.valor?.instalando == true) { if visible { await orq?.seguirInstalacion() } }
        .onChange(of: orq?.plugin.valor?.job) { antes, t in
            if antes?.status == "installing", let t, t.status != "installing" { AccessibilityNotification.Announcement(Textos.instalacion(t)).post() }
        }
        .confirmationDialog(titulo, isPresented: Binding(get: { pregunta != nil }, set: { if !$0 { pregunta = nil } }), presenting: pregunta) { p in
            switch p {
            case .reconectar: Button("Reconectar") { Task { await orq?.reconectar() } }
            case .aislar: Button("Cerrar los tres") { Task { await orq?.aislar() } }
            case .instalar(let v): Button("Instalar \(v)") { Task { await orq?.instalar(v) } }
            }
            Button("Cancelar", role: .cancel) {}
        } message: { p in Text(explicacion(p)) }
    }

    private var titulo: String {
        switch pregunta {
        case .reconectar: "¿Reconectar OpenClaw?"
        case .aislar: "¿Separar a todos los agentes de OpenClaw?"
        case .instalar(let v): "¿Instalar el plugin Fogar \(v)?"
        case nil: ""
        }
    }

    private func explicacion(_ p: Pregunta) -> String {
        switch p {
        case .reconectar: "Afecta a todos: Fogar no contestará durante unos segundos."
        case .aislar: "Ningún agente podrá leer sus otras conversaciones, hablar con otros agentes ni ejecutar fuera de su espacio aparte, tampoco los tuyos. Fogar cambia esos tres ajustes en OpenClaw y nada más; para volver atrás se cambian allí."
        case .instalar:
            (orq?.plugin.valor?.installed.map { "Ahora tienes la \($0). " } ?? "")
                + "Afecta a todos: OpenClaw recarga el plugin (hasta un minuto) y, si un agente está usando una herramienta, puede fallar una vez."
        }
    }

    // MARK: Fogar, plugin and OpenClaw on one line

    private func dibujo(_ orq: Orquestador) -> some View {
        let version = orq.plugin.valor?.installed
        let e = estado(orq)
        let trazo: Color = switch e { case .up: .hueso; case .unknown, nil: .huesoTenue; default: .error }
        return Renglon {
            celda("M-300 58H18Q22 58 22 54V22Q22 18 26 18H64Q68 18 68 22V54Q68 58 72 58H390M33 32C41 30 47 34 54 32C60 29 53 25 49 30C46 34 47 44 41 46C37 47 34 45 33 43M43 39H52", "Fogar")
            celda("M-300 58H22C30 58 30 50 30 46V38H60V46C60 50 60 58 68 58H390M38 38V28M52 38V28", version.map { "Plugin \($0)" } ?? "Plugin Fogar", version == nil ? .huesoTenue : .hueso)
            celda("M-300 58H26C36 58 36 50 31 45C25.2 39.3 23.4 30.7 26.5 23.2C29.6 15.6 36.9 10.7 45 10.7C53.1 10.7 60.4 15.6 63.5 23.2C66.6 30.7 64.8 39.3 59 45C54 50 54 58 64 58H390M38 30V34M52 30V34", "OpenClaw", trazo)
        }
        .accessibilityHidden(true) // the groups below say all of it
    }

    private func celda(_ d: String, _ nombre: String, _ trazo: Color = .hueso) -> some View {
        VStack(spacing: 8) {
            FormaTrazo(d: d, caja: CGRect(x: 0, y: 0, width: 90, height: 66))
                .stroke(trazo, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round, dash: trazo == .hueso ? [] : [4, 5]))
                .frame(height: 66)
                .clipped()
            Text(verbatim: nombre).font(Tipo.texto(13, peso: 550)).foregroundStyle(Color.hueso).lineLimit(1)
        }
        .padding(.top, 10).padding(.bottom, 12)
        .frame(maxWidth: .infinity)
    }

    // MARK: OpenClaw

    private var conectado: Bool { link.state.status?.phase == .ready }

    private func estado(_ orq: Orquestador) -> WireService? {
        orq.estado(vivo: conv.link.casaError == nil ? conv.link.casa?.services?.orchestrator?.estado : nil, conectado: conectado)
    }

    @ViewBuilder private func conexion(_ orq: Orquestador) -> some View {
        let acceso = estado(orq) == nil ? nil : conv.link.casa?.services?.acceso
        Grupo(titulo: "Conexión con OpenClaw") {
            if let e = estado(orq) {
                FilaAjuste(titulo: e == .up ? "Conectado" : e == .reconnecting ? "Reconectando…" : e == .unknown ? "Sin noticias de OpenClaw" : "Sin conexión con OpenClaw",
                           detalle: e == .up ? Textos.permisosOpenClaw(acceso?.scopes) : "Fogar no puede contestar hasta que vuelva.",
                           fallo: orq.falloConexion, fuerte: true) {
                    Button("Reconectar") { pregunta = .reconectar }
                        .buttonStyle(Pildora(pequena: true, ocupado: orq.tarea == .reconectar)).disabled(orq.tarea != nil)
                }
                if let a = orq.avisoConexion, e != .up || a.hasPrefix("Ya") { Text(a).meta().modifier(EnFila()) }
            } else if let f = conectado ? orq.openclaw.fallo : FalloPasarela.sinConexion.texto {
                Reintento(texto: f) { await orq.cargar() }.modifier(EnFila())
            } else { cargando }
            if acceso?.pairing == "pending" {
                Separador()
                VStack(alignment: .leading, spacing: 10) {
                    Text("OpenClaw espera que apruebes este gateway. Ejecuta esto en la máquina de OpenClaw; se conecta solo al aprobarlo.")
                        .font(Tipo.texto(15)).foregroundStyle(Color.hueso).fixedSize(horizontal: false, vertical: true)
                    if let c = acceso?.approve_command { orden(c, "Copiar la orden") }
                }
                .modifier(EnFila())
            } else if acceso?.pairing == "identity_required" {
                Separador()
                FraseFallo(texto: acceso?.identity_error_text ?? "OpenClaw pide la identidad del gateway, y no la tiene. Se arregla en el servidor.").modifier(EnFila())
            }
        }
    }

    private func orden(_ texto: String, _ boton: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(verbatim: texto).font(.system(size: 12, design: .monospaced)).foregroundStyle(Color.hueso)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.noche))
            Button(copiado == texto ? "Copiado" : "Copiar") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(texto, forType: .string)
                copiado = texto
            }
            .buttonStyle(Pildora(pequena: true)).accessibilityLabel(copiado == texto ? "Copiado" : boton)
        }
    }

    private var cargando: some View { Text("Preguntando a OpenClaw…").meta().modifier(EnFila()) }

    // MARK: The agents

    private func agentes(_ orq: Orquestador) -> some View {
        Grupo(titulo: "Dónde ejecuta cada agente") {
            if let lista = orq.agentes.valor {
                if lista.isEmpty { Text("OpenClaw no tiene ningún agente.").meta().modifier(EnFila()) }
                ForEach(Array(lista.enumerated()), id: \.offset) { i, a in
                    if i > 0 { Separador() }
                    HStack(alignment: .firstTextBaseline, spacing: 16) {
                        Text(verbatim: a.agent).font(Tipo.texto(15, peso: 450)).foregroundStyle(Color.hueso).lineLimit(1)
                        Spacer(minLength: 8)
                        Text(Textos.ejecuta(a)).font(Tipo.texto(14)).foregroundStyle(Color.huesoSuave).multilineTextAlignment(.trailing)
                    }
                    .modifier(EnFila())
                    .accessibilityElement(children: .combine)
                }
            } else if let f = orq.agentes.fallo { Reintento(texto: f) { await orq.leerAgentes() }.modifier(EnFila()) } else { cargando }
        }
    }

    private func aislamiento(_ orq: Orquestador) -> some View {
        Grupo(titulo: "Separación entre agentes", pie: orq.aislamiento.valor?.cerrado == false
              ? "«Sin cerrar» es lo que traiga OpenClaw. Fogar propone cerrar los tres." : nil) {
            if let a = orq.aislamiento.valor {
                ForEach(Array(a.settings.enumerated()), id: \.offset) { i, s in
                    if i > 0 { Separador() }
                    FilaAjuste(titulo: Textos.ajusteAislamiento(s.key)) {
                        Text(Textos.estadoAislamiento(s)).font(Tipo.texto(14)).foregroundStyle(Color.huesoSuave)
                    }
                    .accessibilityElement(children: .combine)
                }
                if a.applied == false {
                    Separador()
                    FilaAjuste(titulo: "Guardado, pero OpenClaw todavía no lo ha aplicado.") {
                        Button("Mirar otra vez") { Task { await orq.leerAislamiento() } }.buttonStyle(Pildora(pequena: true))
                    }
                }
                if !a.cerrado {
                    Separador()
                    FilaAjuste(titulo: "Cerrar los tres", detalle: "Cada agente se queda en lo suyo.", fallo: orq.falloAislar, fuerte: true) {
                        Button("Cerrar…") { pregunta = .aislar }
                            .buttonStyle(Pildora(pequena: true, ocupado: orq.tarea == .aislar)).disabled(orq.tarea != nil)
                    }
                }
            } else if let f = orq.aislamiento.fallo { Reintento(texto: f) { await orq.leerAislamiento() }.modifier(EnFila()) } else { cargando }
        }
    }

    // MARK: The plugin

    @ViewBuilder private func plugin(_ orq: Orquestador) -> some View {
        let p = orq.plugin.valor
        let quieto = orq.tarea == nil && p?.instalando != true
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Plugin Fogar").font(Tipo.texto(14, peso: 600)).foregroundStyle(Color.hueso).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(orq.tarea == .comprobar ? "Comprobando…" : "Comprobar ahora") { Task { await orq.comprobar() } }
                    .buttonStyle(Pildora(pequena: true, ocupado: orq.tarea == .comprobar)).disabled(!quieto || p == nil)
            }
            .padding(.leading, 16)
            Grupo {
                if let p {
                    FilaAjuste(titulo: p.installed == nil ? "Sin instalar" : "Instalada",
                               detalle: Textos.fecha(p.checked_at).map { "Comprobado: \(Textos.cuando($0))" }, fallo: orq.falloPlugin, fuerte: true) {
                        if let v = p.installed { Text(verbatim: v).font(Tipo.texto(15)).monospacedDigit().foregroundStyle(Color.huesoSuave) }
                    }
                    if p.warning != nil { Text("No se ha podido mirar si hay versiones nuevas. Estas son las de la última vez.").meta().modifier(EnFila()) }
                    if let t = p.job { Separador(); trabajo(t) }
                } else if let f = orq.plugin.fallo { Reintento(texto: f) { await orq.leerPlugin() }.modifier(EnFila()) } else { cargando }
            }
            if p != nil, let f = orq.plugin.fallo { FraseFallo(texto: f).padding(.leading, 16) }
        }
        if let (v, permisos) = p?.porAceptar, !orq.permisosRechazados { consentimiento(orq, v, permisos, quieto) }
        if let p, let lista = p.available, !lista.isEmpty {
            Grupo(titulo: "Versiones") {
                ForEach(Array(lista.enumerated()), id: \.offset) { i, v in
                    if i > 0 { Separador() }
                    FilaVersion(version: v, nueva: v.version == p.latest, puesta: v.version == p.installed,
                                puede: p.can_install == true, quieto: quieto) { pregunta = .instalar(v.version) }
                }
            }
        }
        if let v = p?.paraInstalarAMano {
            Plegable(titulo: "Instalar a mano", abierto: p?.can_install == false) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(p?.reason == "remote_orchestrator" ? "OpenClaw está en otra máquina, así que se instala allí. Copia estas órdenes:"
                         : p?.reason == "openclaw_not_found" ? "Fogar no encuentra OpenClaw en su máquina. Copia estas órdenes en el servidor donde está:"
                         : "Si el gateway no puede instalarlo, copia estas órdenes en el servidor donde está OpenClaw.")
                        .meta().fixedSize(horizontal: false, vertical: true)
                    orden(Textos.pasosPlugin(v), "Copiar las órdenes")
                }
                .padding(.leading, 16)
            }
        }
    }

    private func trabajo(_ t: PluginFogar.Trabajo) -> some View {
        Group {
            if t.status == "failed", t.reason != "consent_required" { FraseFallo(texto: Textos.instalacion(t)) } else {
                HStack(spacing: 10) {
                    // Fogar at work: the one thing that wears the flame.
                    if t.status == "installing" { Giro().frame(width: 14, height: 14).foregroundStyle(Color.llama) }
                    Text(Textos.instalacion(t)).font(Tipo.texto(15)).foregroundStyle(Color.hueso).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .modifier(EnFila())
        .accessibilityElement(children: .combine)
    }

    private func consentimiento(_ orq: Orquestador, _ v: String, _ p: PluginFogar.Permisos, _ quieto: Bool) -> some View {
        Grupo {
            VStack(alignment: .leading, spacing: 10) {
                Text("El plugin \(v) pide permisos nuevos para el agente").font(Tipo.texto(15, peso: 600)).foregroundStyle(Color.hueso)
                Text("Afecta a todos los que hablan con Fogar.").meta()
                VStack(alignment: .leading, spacing: 4) {
                    ForEach((p.tools ?? []).map { "Herramienta \($0)" } + (p.other ?? []).map { "Otro permiso: \($0)" }, id: \.self) {
                        Text(verbatim: $0).font(Tipo.texto(14)).foregroundStyle(Color.hueso).textSelection(.enabled)
                    }
                }
                HStack(spacing: 8) {
                    Spacer()
                    Button("Ahora no") { orq.permisosRechazados = true }.buttonStyle(Pildora(pequena: true))
                    Button("Aceptar e instalar \(v)") { Task { await orq.instalar(v, aceptando: true) } }
                        .buttonStyle(Pildora(variante: .principal, pequena: true)).disabled(!quieto)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .modifier(EnFila())
        }
    }
}

private struct FilaVersion: View {
    let version: PluginFogar.Version
    let nueva: Bool
    let puesta: Bool
    let puede: Bool
    let quieto: Bool
    let instalar: () -> Void
    @State private var abierta = false

    var body: some View {
        let _ = cuerpo("FilaVersion")
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(verbatim: version.version).font(Tipo.texto(15, peso: 600)).monospacedDigit().foregroundStyle(Color.hueso)
                    if nueva { marca("La más nueva") }
                    if puesta { marca("Instalada") }
                }
                if let d = Textos.fecha(version.published_at) { Text("Publicada el \(Textos.dia(d))").meta() }
                if let n = version.notes, !n.isEmpty {
                    Button(abierta ? "Ocultar novedades" : "Novedades") { abierta.toggle() }
                        .buttonStyle(AccionTexto(fondoEnReposo: false)).padding(.leading, -8)
                        .accessibilityLabel("Novedades de la \(version.version)").accessibilityValue(abierta ? "Abierto" : "Plegado")
                    // From outside: plain text, never markup nor links.
                    if abierta {
                        Text(verbatim: String(n.prefix(4000))).font(Tipo.texto(14)).foregroundStyle(Color.huesoSuave)
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Spacer(minLength: 8)
            if !puesta, puede {
                Button("Instalar…", action: instalar).buttonStyle(Pildora(pequena: true)).disabled(!quieto)
                    .accessibilityLabel("Instalar la \(version.version)")
            }
        }
        .modifier(EnFila())
    }

    private func marca(_ t: String) -> some View {
        Text(t).font(Tipo.texto(11, peso: 600)).foregroundStyle(Color.hueso)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.veloAlto))
    }
}
