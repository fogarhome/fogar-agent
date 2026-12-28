import FogarWire
import SwiftUI

/// Actividad: to see how each of Fogar's jobs goes (Sito: «monitorizar»). Nothing is answered here
/// and no chat is shown: a button goes to the job's own. On the left, what waits and what is under
/// way; on the right, the chosen one on Fogar's line.
struct ActividadView: View {
    @Environment(Conversacion.self) private var conv
    @Environment(AgentLink.self) private var link
    @Environment(Bandeja.self) private var bandeja
    @Environment(\.ventanaVisible) private var visible
    @State private var elegido: String?
    @FocusState private var conTeclado: String?

    var body: some View {
        let _ = cuerpo("ActividadView")
        let listo = link.state.status?.phase == .ready
        let trabajos = Trabajo.lista(conv.lista, corren: conv.link.enMarcha, piden: bandeja.pendientes, permite: bandeja.permite)
        let orden = Trabajo.Estado.allCases.flatMap { e in trabajos.filter { $0.estado == e } }
        // The one chosen, or the first when it is over.
        let actual = orden.first { $0.id == elegido } ?? orden.first
        GeometryReader { g in
            MarcoSeccion(titulo: "Actividad", ancho: min(max(g.size.width * 0.39, 300), 440)) {
                VStack(alignment: .leading, spacing: 0) {
                    ResumenActividad(texto: Textos.resumenTrabajos(orden), vacio: orden.isEmpty, aviso: conv.avisoLista(listo: listo))
                        .padding(.horizontal, 20).padding(.bottom, 8)
                    ScrollView { filas(orden, actual: actual, viva: conv.vivo && listo) }
                }
            } contenido: {
                if let actual {
                    DetalleTrabajo(trabajo: actual, viva: conv.vivo && listo).id(actual.id)
                } else {
                    Pagina(titulo: "") {
                        Text("Aquí verás cómo va cada trabajo que pidas en un chat.").font(Tipo.sub).suave()
                    }
                }
            }
        }
        // Nothing is asked for, nor redrawn, while this is not in sight.
        .onAppear { conv.link.mirarActividad(visible) }
        .onChange(of: visible) { _, v in conv.link.mirarActividad(v) }
        .onDisappear { conv.link.mirarActividad(false) }
    }

    // MARK: Rows

    private func filas(_ orden: [Trabajo], actual: Trabajo?, viva: Bool) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Trabajo.Estado.allCases, id: \.self) { e in
                let suyos = orden.filter { $0.estado == e }
                if !suyos.isEmpty {
                    Text(Textos.grupoTrabajos(e)).font(Tipo.texto(12, peso: 600)).foregroundStyle(Color.huesoTenue)
                        .padding(.leading, 10).padding(.top, 10).padding(.bottom, 3)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(suyos) { t in
                        FilaTrabajo(trabajo: t, activa: t.id == actual?.id, viva: viva) { elegido = t.id }
                            .focused($conTeclado, equals: t.id)
                    }
                }
            }
        }
        .padding(.leading, 10).padding(.bottom, 10)
        .onMoveCommand { d in
            guard d == .up || d == .down, let i = orden.firstIndex(where: { $0.id == actual?.id }) else { return }
            elegido = orden[min(max(i + (d == .down ? 1 : -1), 0), orden.count - 1)].id
            conTeclado = elegido
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Trabajos")
    }
}

/// How many wait and run; or why that is not known now.
private struct ResumenActividad: View {
    let texto: String
    /// No job at all.
    let vacio: Bool
    let aviso: AvisoLista?
    @Environment(AgentLink.self) private var link
    @Environment(Navegacion.self) private var nav

    var body: some View {
        let _ = cuerpo("ResumenActividad")
        VStack(alignment: .leading, spacing: 4) {
            switch aviso {
            case .sinAgente?, .sinGateway?, .fallida?:
                let s = link.state.status
                let casa = [s?.account?.home, s?.gateway?.name].compactMap { $0 }.first { !$0.isEmpty }
                FraseFallo(texto: aviso == .fallida ? "No se ha podido saber qué hay en marcha." : Textos.avisoLista(aviso!, casa: casa))
                if !vacio { Text("Se ve lo último que se supo.").suave() }
                if aviso != .fallida {
                    Button("Ver conexión") { nav.abrirAjustes(.conexion) }.buttonStyle(EnlaceBoton())
                }
            case .cargando?:
                HStack(spacing: 8) {
                    Giro().frame(width: 12, height: 12)
                    Text("Mirando qué hay en marcha…")
                }
                .suave()
            case .ninguna?, nil:
                Text(texto).suave()
            }
        }
        .font(Tipo.texto(14))
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct FilaTrabajo: View {
    let trabajo: Trabajo
    let activa: Bool
    let viva: Bool
    let elegir: () -> Void
    @State private var hover = false

    var body: some View {
        let _ = cuerpo("FilaTrabajo")
        // What is looked at joins the detail: its veil goes to the edge.
        let forma = UnevenRoundedRectangle(topLeadingRadius: 12, bottomLeadingRadius: 12,
                                           bottomTrailingRadius: activa ? 0 : 12, topTrailingRadius: activa ? 0 : 12)
        Button(action: elegir) {
            HStack(alignment: .top, spacing: 12) {
                SelloTrabajo(estado: trabajo.estado, viva: viva, tam: 26)
                VStack(alignment: .leading, spacing: 2) {
                    TituloTrabajo(chat: trabajo.chat)
                        .font(Tipo.texto(trabajo.estado == .espera ? 17 : 15, peso: 650)).foregroundStyle(Color.hueso)
                        .lineLimit(2)
                    if trabajo.estado == .espera {
                        Text("Necesita tu permiso").font(Tipo.texto(13.5, peso: 650)).foregroundStyle(Color.sobreAccion)
                            .padding(.horizontal, 10).padding(.vertical, 3)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.accion))
                            .padding(.vertical, 3)
                    }
                    Group {
                        if let p = trabajo.permisos.first { Text(Textos.paraQue(p)).lineLimit(2) }
                        else { Text(viva ? trabajo.ahora : "Estaba en marcha").lineLimit(1) }
                    }
                    .font(Tipo.texto(14, peso: 500)).foregroundStyle(Color.hueso)
                    PieTrabajo(fin: trabajo.estado == .espera ? Bandeja.caduca(trabajo.permisos.first?.expires_at) : nil,
                               desde: trabajo.estado == .marcha && viva ? trabajo.desde : nil, grupo: trabajo.chat?.group)
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.leading, 10).padding(.trailing, activa ? 22 : 12).padding(.vertical, 8)
            .background(forma.fill(activa ? Color.veloAlto : hover ? .velo : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .padding(.trailing, activa ? 0 : 10)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(activa ? [.isButton, .isSelected] : .isButton)
    }
}

/// Reads the open chat only for one the gateway has not titled.
private struct TituloTrabajo: View {
    let chat: WireSummary?
    @Environment(Conversacion.self) private var conv

    var body: some View {
        let _ = cuerpo("TituloTrabajo")
        Text(Self.texto(chat, conv))
    }

    static func texto(_ chat: WireSummary?, _ conv: Conversacion) -> String {
        guard let c = chat else { return "Un chat que no está en la lista" }
        let sinNombre = (c.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return Textos.tituloConversacion(c, primerMensaje: sinNombre && conv.cabecera?.id == c.id ? conv.primerMensaje : nil)
    }
}

/// «Caduca en 29 min · Casa», «Desde hace 2 min · Casa».
private struct PieTrabajo: View {
    /// When its permission expires, or since when it runs: what its row counts, if anything.
    let fin: Date?
    let desde: Date?
    let grupo: String?

    var body: some View {
        let _ = cuerpo("PieTrabajo")
        if fin != nil || desde != nil || grupo != nil {
            CadaMinuto(de: fin ?? desde) { ahora in
                let caduca = fin.map { f in Textos.minutosPara(f, ahora: ahora).map { "Caduca en \($0)" } ?? "Caducando…" }
                let lleva = desde.map { "Desde " + Textos.hace($0, ahora: ahora) }
                Text([caduca ?? lleva, grupo].compactMap { $0 }.joined(separator: " · "))
                    .font(Tipo.texto(12.5)).foregroundStyle(Color.huesoTenue).lineLimit(1)
            }
        }
    }
}

/// Apart from the detail: a new step does not count its minutes again.
private struct Empezo: View {
    let desde: Date

    var body: some View {
        let _ = cuerpo("Empezo")
        CadaMinuto(de: desde) { Text("Empezó \(Textos.hace(desde, ahora: $0)).") }
    }
}

/// The minutes to or from a date, moved on as each one passes and only while they are in sight.
private struct CadaMinuto<C: View>: View {
    let de: Date?
    @ViewBuilder let contenido: (Date) -> C
    @Environment(\.ventanaVisible) private var visible

    var body: some View {
        let _ = cuerpo("CadaMinuto")
        if let de, visible {
            // Half a second past each whole minute, so the count has already changed.
            let resto = (Date.now.timeIntervalSince(de) - 0.5).truncatingRemainder(dividingBy: 60)
            TimelineView(.periodic(from: .now - (resto < 0 ? resto + 60 : resto), by: 60)) { contenido($0.date) }
        } else {
            contenido(.now)
        }
    }
}

/// The job's sign: a lock for what waits for the person, the ember for what runs, a pause for what
/// waits for someone else. Offline nothing burns.
private struct SelloTrabajo: View {
    let estado: Trabajo.Estado
    let viva: Bool
    let tam: CGFloat
    /// The big one breathes; in the rows it would be many.
    var late = false

    var body: some View {
        let _ = cuerpo("SelloTrabajo")
        ZStack {
            switch estado {
            case .espera:
                Circle().fill(Color.accion)
                Image(systemName: "lock.fill").font(.system(size: tam * 0.44, weight: .semibold)).foregroundStyle(Color.sobreAccion)
            case .marcha where viva:
                // The line ends at its edge.
                if late { Circle().fill(Color.llama.opacity(0.22)) }
                Brasa(tam: tam * 0.4, fija: !late)
            case .marcha:
                Circle().strokeBorder(Color.huesoTenue, style: .init(lineWidth: 2, dash: [3, 4]))
            case .otro:
                Circle().strokeBorder(Color.hueso, lineWidth: 2)
                Image(systemName: "pause.fill").font(.system(size: tam * 0.38)).foregroundStyle(Color.hueso)
            }
        }
        .frame(width: tam, height: tam)
        .accessibilityHidden(true)
    }
}

/// The chosen job: its steps on the line, down to where it is now and the way to its chat.
private struct DetalleTrabajo: View {
    let trabajo: Trabajo
    let viva: Bool
    @Environment(Conversacion.self) private var conv
    @Environment(Navegacion.self) private var nav
    @State private var detalles = false
    @State private var entero = false

    /// The line's column, as wide as the big sign.
    private static let hilo = MedidaHilo(x: 31, ancho: 74)

    var body: some View {
        let _ = cuerpo("DetalleTrabajo")
        let pasos = trabajo.pasos
        Pagina(titulo: TituloTrabajo.texto(trabajo.chat, conv)) {
            if let c = trabajo.chat {
                HStack(alignment: .top, spacing: 34) {
                    if let g = c.group { dato("Grupo", g) }
                    dato("Quién lo ve", c.private ? "Solo tú" : "Toda la casa")
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                if let n = trabajo.turno?.steps_left_out, n > 0 {
                    Text(n == 1 ? "y 1 paso antes" : "y \(n) pasos antes").meta()
                        .padding(.leading, Self.hilo.ancho + 8)
                        .frame(height: 28)
                        .background(alignment: .leading) {
                            Rectangle().fill(Color.hueso).frame(width: 1.6).padding(.leading, Self.hilo.x - 0.8)
                        }
                }
                if let t = trabajo.turno, !pasos.isEmpty {
                    // As the chat's steps take it: a turn of which only the steps are known.
                    PasosTurno(turno: WireTurn(turn_id: t.turn_id, source: .mine, by_name: nil, by_self: true, reply: "",
                                               progress: t.progress, tool: t.tool, outcome: nil, error_code: nil,
                                               history_id: nil, steps: []), pasos: pasos)
                        .environment(\.hilo, Self.hilo)
                        .environment(\.esperaPermiso, trabajo.estado != .marcha)
                }
                HStack(alignment: .top, spacing: 20) {
                    SelloTrabajo(estado: trabajo.estado, viva: viva, tam: 62, late: true)
                    ahora
                }
            }
        }
    }

    private func dato(_ nombre: String, _ valor: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(nombre).font(Tipo.texto(12.5)).foregroundStyle(Color.huesoTenue)
            Text(valor).font(Tipo.texto(15, peso: 600)).foregroundStyle(Color.hueso)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var ahora: some View {
        let permiso = trabajo.permisos.first
        VStack(alignment: .leading, spacing: 6) {
            Text(titulo).font(Tipo.texto(28, peso: 600)).foregroundStyle(Color.hueso)
                .padding(.top, 13)
                .accessibilityAddTraits(.isHeader)
            Group {
                switch trabajo.estado {
                case .espera:
                    if let permiso { Text(Textos.paraQue(permiso) + ".") }
                    if trabajo.permisos.count > 1 { Text("Pide \(trabajo.permisos.count) permisos, uno detrás de otro.") }
                    if let fin = Bandeja.caduca(permiso?.expires_at) {
                        CadaMinuto(de: fin) { a in
                            Text(Textos.minutosPara(fin, ahora: a).map { "Tienes \($0) para contestar." } ?? "Se acaba el tiempo para contestar.")
                                .font(Tipo.texto(16, peso: 600)).foregroundStyle(Color.hueso)
                        }
                    }
                case .otro:
                    if let permiso { Text(Textos.paraQue(permiso) + ".") }
                    Text("Tu cuenta no puede aprobarlo. Lo hace quien administra Fogar.")
                case .marcha:
                    Text(viva ? trabajo.ahora : "Es lo último que se supo.")
                    if viva, let desde = trabajo.desde {
                        Empezo(desde: desde)
                    }
                }
            }
            .font(Tipo.sub).suave()
            Button(action: irAlChat) {
                Label(trabajo.estado == .espera ? "Responder en el chat de este trabajo" : "Abrir su chat",
                      systemImage: "arrowshape.turn.up.right")
            }
            .buttonStyle(Pildora(variante: trabajo.estado == .espera ? .principal : .discreto, pequena: trabajo.estado != .espera))
            // Offline only the chat already here can be shown.
            .disabled(!conv.vivo && conv.cabecera?.id != trabajo.id)
            .padding(.top, 12)
            if let permiso, !permiso.summary.isEmpty {
                Rectangle().fill(Color.veta).frame(height: 1).padding(.top, 22)
                DisclosureGroup(isExpanded: $detalles) {
                    Resumen(texto: permiso.summary, comando: permiso.kind == .exec, abierto: $entero).padding(.top, 8)
                } label: {
                    Text("Detalles técnicos").font(Tipo.texto(14, peso: 600)).suave()
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var titulo: String {
        switch trabajo.estado {
        case .espera: "Necesita tu permiso"
        case .otro: "Espera a otra persona"
        case .marcha: viva ? "Trabajando" : "Estaba en marcha"
        }
    }

    private func irAlChat() {
        if let id = ListaConversaciones.aAbrir(trabajo.id, abierta: conv.abriendo ?? conv.cabecera?.id, vivo: conv.vivo) {
            conv.abrirAhora(id)
        }
        nav.ir(.conversacion)
    }
}
