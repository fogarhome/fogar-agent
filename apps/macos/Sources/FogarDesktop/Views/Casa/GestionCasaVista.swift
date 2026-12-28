import SwiftUI

/// «Desde Fogar», in a device's detail: what may be done with it, and by whom.
struct DesdeFogar: View {
    let id: String
    @Environment(Casa.self) private var casa

    var body: some View {
        if let p = casa.politicas {
            let modo = p.modo(id), sin = p.sinClasificar.contains(id) && modo == .catalogo
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Text("Desde Fogar").font(Tipo.texto(14, peso: 600)).foregroundStyle(Color.hueso)
                    Spacer(minLength: 8)
                    // Nothing kept: there is no «catálogo» to go back to.
                    let opciones = p.opciones(id).filter { !(sin && $0 == .catalogo && p.guardadas[id] == nil) }.map { (id: $0, nombre: $0.titulo) }
                    SelectorPildora(titulo: "Qué se puede hacer desde Fogar", opciones: opciones, vacio: "Sin clasificar", elegida: sin ? nil : modo, elegir: guardar)
                        .disabled(EstadoGuardado.guardando(casa.guardados[id]))
                }
                Text(p.explica(id)).font(Tipo.texto(13)).foregroundStyle(Color.huesoSuave).fixedSize(horizontal: false, vertical: true)
                EstadoGuardado(guardado: casa.guardados[id])
            }
            .padding(.top, 10)
            .overlay(alignment: .top) { Rectangle().fill(Color.veta).frame(height: 1) }
        }
    }

    private func guardar(_ m: ModoCasa) {
        guard m != casa.politicas?.guardadas[id] ?? .catalogo else { return }
        Task { await casa.clasificar(id, m) }
    }
}

/// How saving went, in words.
private struct EstadoGuardado: View {
    let guardado: Casa.Guardado?

    static func guardando(_ g: Casa.Guardado?) -> Bool { if case .va? = g { true } else { false } }

    var body: some View {
        Group {
            switch guardado {
            case .va: Text("Guardando…").meta()
            case .hecho: Text("Guardado").meta()
            case .fallo(let t): FraseFallo(texto: t)
            case nil: EmptyView()
            }
        }
        .onChange(of: guardado) { _, g in
            if case .fallo(let t)? = g { AccessibilityNotification.Announcement(t).post() }
            if g == .hecho { AccessibilityNotification.Announcement("Guardado").post() }
        }
    }
}

/// What Fogar does not know, all together: one press each.
struct SinClasificar: View {
    let aparatos: [Aparato]
    @Environment(Casa.self) private var casa

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Fogar no sabe qué hay detrás de estos aparatos: solo los usa quien tiene permiso para abrir puertas, y confirmando. Marca «Cotidiano» lo que pueda usar sin preguntar cualquiera que controle la casa, y los asistentes. No lo hagas con lo que abra una puerta o encienda una caldera.")
                .font(Tipo.texto(14)).suave().fixedSize(horizontal: false, vertical: true).frame(maxWidth: 620, alignment: .leading)
            if aparatos.isEmpty { Text("Ninguno sin clasificar con ese nombre ni en esa habitación.").suave() } else {
                Grupo { Filas(datos: aparatos) { a in fila(a) } }
            }
        }
    }

    private func fila(_ a: Aparato) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(a.nombre).font(Tipo.texto(15, peso: 550)).foregroundStyle(Color.hueso)
                    Text([casa.sala(a), Self.clase(a)].compactMap(\.self).joined(separator: " · ")).meta()
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if let p = casa.politicas {
                    HStack(spacing: 6) {
                        ForEach(p.opciones(a.id).filter { $0 != .catalogo }) { m in
                            Button(m.titulo) { Task { await casa.clasificar(a.id, m) } }.buttonStyle(PildoraCasa(activo: p.modo(a.id) == m)).help(m.explica)
                                .accessibilityAddTraits(p.modo(a.id) == m ? .isSelected : [])
                        }
                    }
                    .disabled(EstadoGuardado.guardando(casa.guardados[a.id]))
                    .accessibilityElement(children: .contain).accessibilityLabel("Clasificar \(a.nombre)")
                }
            }
            EstadoGuardado(guardado: casa.guardados[a.id])
        }
        .modifier(EnFila())
    }

    private static func clase(_ a: Aparato) -> String {
        switch a.real.dominio {
        case "scene": "Escena"
        case "script": "Guion"
        case "button": "Botón"
        case "valve": "Válvula"
        case "siren": "Sirena"
        default: a.dibujo.familia.titulo
        }
    }
}

/// What is kept for devices that are hidden or gone.
struct AjustesSueltos: View {
    @Environment(Casa.self) private var casa

    var body: some View {
        let l = casa.politicasSueltas
        if !l.isEmpty {
            Grupo(titulo: "Otros ajustes guardados", pie: "De aparatos ocultos o que ya no están en Home Assistant, y «Cotidiano» que hoy no vale. Podrían volver a contar.") {
                ForEach(l, id: \.id) { s in
                    if s.id != l.first?.id { Separador() }
                    VStack(alignment: .leading, spacing: 6) {
                        FilaSuelta(nombre: s.nombre, modo: s.modo.titulo) {
                            Button("Quitar") { Task { await casa.clasificar(s.id, .catalogo) } }.buttonStyle(AccionTexto())
                                .disabled(EstadoGuardado.guardando(casa.guardados[s.id])).accessibilityLabel("Quitar el ajuste de \(s.nombre)")
                        }
                        EstadoGuardado(guardado: casa.guardados[s.id])
                    }
                    .modifier(EnFila())
                }
            }
            .padding(.top, 14)
        }
    }

    private struct FilaSuelta<B: View>: View {
        let nombre: String
        let modo: String
        @ViewBuilder let boton: B
        var body: some View {
            HStack(spacing: 12) {
                Text(nombre).font(Tipo.texto(15)).foregroundStyle(Color.hueso).lineLimit(1)
                Spacer(minLength: 8)
                Text(modo).font(Tipo.texto(14)).foregroundStyle(Color.huesoSuave)
                boton
            }
        }
    }
}

/// «Actividad de la casa»: who did what, when and how it ended.
struct PaginaActividadCasa: View {
    @Environment(Casa.self) private var casa
    @Environment(\.ventanaVisible) private var visible
    @State private var hechos: ActividadCasa

    init(_ p: any PuertaCasa) { _hechos = State(initialValue: ActividadCasa(p)) }

    var body: some View {
        Pagina(titulo: "Actividad de la casa") {
            Text("Cada orden que se da a la casa desde Fogar: quién, qué y cómo acabó").font(Tipo.texto(15)).suave().padding(.top, -14)
            if let filas = hechos.filas {
                if filas.isEmpty { Text("Todavía no hay ninguna. En cuanto alguien encienda una luz o baje una persiana desde Fogar, sale aquí.").suave() }
                ForEach(ActividadCasa.porDias(filas), id: \.filas.first?.id) { d in
                    Grupo(titulo: d.dia) { Filas(datos: d.filas) { fila($0) } }
                }
            } else if hechos.fallo == nil { Text("Cargando la actividad…").suave() }
            if let f = hechos.fallo { FraseFallo(texto: f) }
            if hechos.fallo != nil || hechos.hayMas {
                Button(hechos.fallo == nil ? "Ver más" : "Probar otra vez") { Task { if hechos.fallo == nil { await hechos.leerMas() } else { await hechos.reintentar() } } }
                    .buttonStyle(Pildora(pequena: true, ocupado: hechos.leyendo)).disabled(hechos.leyendo)
            }
        }
        .task(id: visible) { if visible { await hechos.seguir(casa.movimientos()) } }
    }

    private func fila(_ h: HechoCasa) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(Textos.fechaGateway(h.at).map(TextosCasa.hora) ?? "").font(Tipo.texto(14)).foregroundStyle(Color.huesoSuave).monospacedDigit().frame(width: 40, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(h.verbo) · \(casa.aparato(h.entity_id)?.nombre ?? TextosCasa.nombreDeId(h.entity_id))").font(Tipo.texto(15, peso: 550)).foregroundStyle(Color.hueso)
                Text(h.quien).meta()
                if let p = h.porque { Text(p).meta() }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            HStack(spacing: 5) {
                if h.esFallo { EstadoIcono(tono: .bad, tam: 12) }
                Text(h.resultado).font(Tipo.texto(14, peso: h.esFallo ? 550 : 450)).foregroundStyle(h.esFallo ? Color.error : .huesoSuave)
            }
            .fixedSize()
        }
        .modifier(EnFila())
        .accessibilityElement(children: .combine)
    }
}

/// «Decir algo», from Casa's first page. What is being written survives closing it.
struct BotonDecir: View {
    @State private var voz: VozCasa
    @State private var abierto = false
    private let sesionVieja: Bool
    @Environment(Navegacion.self) private var nav

    init(puerta: any PuertaCasa, sesionVieja: Bool) {
        _voz = State(initialValue: VozCasa(puerta))
        self.sesionVieja = sesionVieja
    }

    var body: some View {
        Button { abierto = true } label: { Label("Decir algo", systemImage: "speaker.wave.2") }
            .buttonStyle(Pildora(pequena: true))
            .help("Decir algo por un altavoz de la casa")
            .popover(isPresented: $abierto, arrowEdge: .bottom) {
                if sesionVieja {
                    SesionSinVoz {
                        abierto = false
                        nav.abrirAjustes(.cuenta) { nav.pedirCierre = true }
                    }
                } else { DecirAlgo(voz: voz) }
            }
    }
}

/// «Decir algo» in a session from before it existed: why not yet, and the way to it.
struct SesionSinVoz: View {
    let cerrar: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Decir algo por un altavoz").font(Tipo.texto(16, peso: 650)).foregroundStyle(Color.hueso).accessibilityAddTraits(.isHeader)
            Text(VozCasa.sesionVieja).foregroundStyle(Color.huesoSuave).fixedSize(horizontal: false, vertical: true)
            Button("Cerrar sesión…", action: cerrar).buttonStyle(Pildora(pequena: true))
        }
        .font(Tipo.texto(14))
        .padding(16).frame(width: 360, alignment: .leading)
        .background(Color.piedra)
    }
}

struct DecirAlgo: View {
    @Bindable var voz: VozCasa
    @FocusState private var foco: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Decir algo por un altavoz").font(Tipo.texto(16, peso: 650)).foregroundStyle(Color.hueso).accessibilityAddTraits(.isHeader)
            if let l = voz.altavoces {
                if l.isEmpty { Text("No hay ningún aparato de la casa que pueda sonar.").suave() } else { formulario(l) }
            } else if let f = voz.noCarga {
                FraseFallo(texto: f)
                Button("Probar otra vez") { Task { await voz.cargar() } }.buttonStyle(Pildora(pequena: true))
            } else { Text("Buscando los altavoces…").suave() }
        }
        .font(Tipo.texto(14))
        .padding(16).frame(width: 360, alignment: .leading)
        .background(Color.piedra)
        .task { await voz.cargar() }
        .onChange(of: voz.paso) { _, p in
            switch p {
            case .enviado(let t), .fallo(let t): AccessibilityNotification.Announcement(t).post()
            default: break
            }
        }
    }

    @ViewBuilder private func formulario(_ l: [AparatoHogar]) -> some View {
        HStack {
            Text("Dónde").foregroundStyle(Color.hueso)
            Spacer(minLength: 8)
            SelectorPildora(titulo: "Dónde suena", opciones: l.map { ($0.id, $0.connected == false ? "\($0.name) (sin conexión)" : $0.name) }, elegida: voz.destino) { voz.destino = $0 }
        }
        Campo(etiqueta: "Qué dice", pista: "Suena tal cual, sin pasar por el agente.", error: voz.largo, campo: {
            TextField("La cena está lista", text: $voz.texto).onSubmit { Task { await voz.decir() } }
        }, enfocado: $foco)
        .onAppear { foco = true }
        HStack(spacing: 10) {
            switch voz.paso {
            case .enviado(let t): Text(t).foregroundStyle(Color.huesoSuave)
            case .fallo(let t): FraseFallo(texto: t)
            default: EmptyView()
            }
            Spacer(minLength: 8)
            Button("Decirlo") { Task { await voz.decir() } }
                .buttonStyle(Pildora(variante: .principal, pequena: true, ocupado: voz.paso == .enviando)).disabled(!voz.puede)
        }
    }
}
