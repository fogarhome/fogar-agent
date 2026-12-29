import SwiftUI

// The pieces the people and device pages of Ajustes share: rows that open something, forms with
// their label on the left, and the bar and the sheets that save.

/// The page's content, or that it is on its way, or why it is not there.
struct SegunCarga<Contenido: View>: View {
    let modelo: ModeloHogar
    @ViewBuilder let contenido: Contenido

    var body: some View {
        switch modelo.carga {
        case .lista: contenido
        case .cargando:
            HStack(spacing: 10) {
                Giro().frame(width: 14, height: 14)
                Text("Cargando…")
            }
            .font(Tipo.cuerpo).foregroundStyle(Color.huesoSuave).padding(.horizontal, 16)
            .accessibilityElement(children: .combine)
        case .fallo(let por):
            Grupo {
                HStack(spacing: 16) {
                    FraseFallo(texto: por)
                    Spacer(minLength: 8)
                    Button("Reintentar") { Task { await modelo.cargar() } }.buttonStyle(Pildora(pequena: true))
                }
                .modifier(EnFila())
            }
        }
    }
}

extension View {
    /// Loads when the page appears and again when the agent comes back.
    func carga(_ modelo: ModeloHogar, _ link: AgentLink) -> some View {
        task(id: link.state.status?.phase) { await modelo.cargar() }
    }

    /// The page has something that leaving it would lose: a jump elsewhere asks first (`Navegacion.ir`).
    func declaraSinGuardar(_ hay: Bool, cambiaClave: Bool = false) -> some View { modifier(DeclaraSinGuardar(hay: hay, cambiaClave: cambiaClave)) }

    /// «Volver» with something unsaved.
    func preguntaSinGuardar(_ visible: Binding<Bool>, puede: Bool, guardar: @escaping () -> Void, descartar: @escaping () -> Void) -> some View {
        confirmationDialog("Hay cambios sin guardar", isPresented: visible) {
            Button("Guardar", action: guardar).disabled(!puede)
            Button("Descartar", role: .destructive, action: descartar)
            Button("Seguir aquí", role: .cancel) {}
        } message: { Text("Si sales ahora sin guardarlos, se pierden.") }
    }
}

private struct DeclaraSinGuardar: ViewModifier {
    let hay: Bool
    let cambiaClave: Bool
    @Environment(Navegacion.self) private var nav
    @State private var pagina = UUID()

    func body(content: Content) -> some View {
        content
            .onChange(of: [hay, cambiaClave], initial: true) { nav.declarar(pagina, sinGuardar: hay, cambiaClave: cambiaClave) }
            .onDisappear { nav.declarar(pagina, sinGuardar: false) }
    }
}

/// A page whose state never passes from one account to the next. While the agent is away (it
/// restarts) it is still the last one's, with what was being typed.
struct PorCuenta<Contenido: View>: View {
    @ViewBuilder let contenido: Contenido
    @Environment(AgentLink.self) private var link
    @State private var ultima: String?

    var body: some View {
        let actual = AgentLink.duena(link.state)
        contenido.id(actual ?? ultima)
            .onChange(of: actual, initial: true) { _, a in if let a { ultima = a } }
    }
}

/// The page's own buttons go beside its title, or, where they would leave no room for it (a narrow
/// window, with the pills of what waits), at the top of its content.
struct SitioAcciones: ViewModifier {
    let caben: CGFloat
    @Binding var arriba: Bool
    func body(content: Content) -> some View {
        content.onGeometryChange(for: Bool.self) { $0.size.width >= caben } action: { arriba = $0 }
    }
}

/// A row that opens a page.
struct FilaAbrir: View {
    let titulo: String
    var detalle: String?
    var derecha: String?
    let abrir: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: abrir) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(titulo).font(Tipo.texto(15, peso: 550)).foregroundStyle(Color.hueso)
                    if let detalle { Text(detalle).meta() }
                }
                .lineLimit(1).truncationMode(.tail).help(titulo)
                Spacer(minLength: 8)
                if let derecha { Text(derecha).font(Tipo.texto(14)).foregroundStyle(Color.huesoSuave).lineLimit(1).fixedSize() }
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.hueso)
                    .accessibilityHidden(true)
            }
            .modifier(EnFila())
            .background(hover ? Color.velo : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityElement(children: .combine)
    }
}

/// The rows of a `Grupo` made from a list, with their separators. Lazy: sixty devices are many.
struct Filas<Dato: Identifiable, Fila: View>: View {
    let datos: [Dato]
    @ViewBuilder let fila: (Dato) -> Fila

    var body: some View {
        LazyVStack(spacing: 0) {
            ForEach(datos) { d in
                if d.id != datos.first?.id { Separador() }
                fila(d)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: Medida.radioBloque))
    }
}

extension EnvironmentValues {
    /// The form is in a narrow column: each label goes over its control.
    @Entry var formaApilada = false
}

/// One line of a form: its label on the left, the control in a column shared by all.
struct FilaForma<Control: View>: View {
    let titulo: String
    var pista: String?
    var error: String?
    @ViewBuilder let control: Control
    @Environment(\.formaApilada) private var apilada

    var body: some View {
        let sitio = apilada ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 16))
        sitio {
            Text(titulo).font(Tipo.texto(15, peso: 450)).foregroundStyle(Color.hueso)
                .frame(width: apilada ? nil : 198, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                control
                if let error { FraseFallo(texto: error) } else if let pista { Text(pista).meta().fixedSize(horizontal: false, vertical: true) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 7)
    }
}

/// A text field of a form. `secreto`: a password, never shown nor read aloud.
struct CampoForma: View {
    let titulo: String
    @Binding var texto: String
    var pista: String?
    var error: String?
    var secreto = false
    var alAceptar: () -> Void = {}

    var body: some View {
        FilaForma(titulo: titulo, pista: pista, error: error) {
            Caja(titulo: titulo, texto: $texto, error: error, secreto: secreto, alAceptar: alAceptar).frame(maxWidth: 300)
        }
    }
}

/// The field alone.
struct Caja: View {
    let titulo: String
    @Binding var texto: String
    var ejemplo = ""
    var error: String?
    var secreto = false
    var alAceptar: () -> Void = {}
    /// Ready to type in as soon as it appears.
    var enfocada = false
    @FocusState private var foco: Bool
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Group {
            if secreto { SecureField(ejemplo, text: $texto) } else { TextField(ejemplo, text: $texto) }
        }
        .textFieldStyle(.plain).font(Tipo.texto(15)).foregroundStyle(Color.hueso)
        .padding(.horizontal, 11).frame(height: 32)
        // Off, it stops looking like a place to type; what it says stays readable.
        .background(RoundedRectangle(cornerRadius: 9).fill(isEnabled ? Color.noche : .clear))
        .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(error != nil ? Color.error : isEnabled ? .bordeControl : .veta, lineWidth: 1) }
        .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(Color.huesoSuave, lineWidth: 2).padding(-2.5).opacity(foco ? 1 : 0) }
        .focused($foco)
        .onAppear { if enfocada { foco = true } }
        .onSubmit(alAceptar)
        .onChange(of: error) { _, e in if let e { AccessibilityNotification.Announcement(e).post() } }
        .accessibilityLabel(titulo)
        .accessibilityHint(error ?? "")
    }
}

/// One choice of a list, as a pill with its menu.
struct SelectorPildora<ID: Hashable>: View {
    let titulo: String
    let opciones: [(id: ID, nombre: String)]
    /// What the pill says while nothing of the list is chosen.
    var vacio = "Elige…"
    let elegida: ID?
    let elegir: (ID) -> Void

    var body: some View {
        let nombre = opciones.first { $0.id == elegida }?.nombre ?? vacio
        Menu {
            ForEach(opciones, id: \.id) { o in
                Toggle(o.nombre, isOn: Binding(get: { o.id == elegida }, set: { _ in elegir(o.id) }))
            }
        } label: {
            EtiquetaDesplegable(texto: nombre)
        }
        .menuStyle(.button).buttonStyle(Pildora(pequena: true)).menuIndicator(.hidden)
        .help(nombre)
        .accessibilityLabel(titulo).accessibilityValue(nombre)
    }
}

/// A few exclusive choices, side by side. None may be chosen.
struct Segmentado<Valor: Hashable>: View {
    let titulo: String
    let opciones: [(valor: Valor, nombre: String)]
    let elegida: Valor?
    let elegir: (Valor) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(opciones, id: \.valor) { o in
                let si = o.valor == elegida
                Button { elegir(o.valor) } label: {
                    Text(o.nombre).font(Tipo.texto(14, peso: 550)).lineLimit(1)
                        .foregroundStyle(si ? Color.sobreAccion : .huesoSuave)
                        .padding(.horizontal, 14).frame(height: 28)
                        .background(Capsule().fill(si ? Color.accion : .clear))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(si ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Capsule().fill(Color.velo))
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(titulo)
    }
}

/// A box to tick, its name and what it gives; `bloqueo` says why it cannot be ticked.
struct Casilla: View {
    let titulo: String
    var detalle: String?
    var bloqueo: String?
    let marcada: Bool
    let marcar: (Bool) -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let nota = [detalle, isEnabled ? bloqueo : nil].compactMap { $0.flatMap { $0.isEmpty ? nil : $0 } }.joined(separator: ". ")
        // What is ticked can always be taken away.
        let activa = isEnabled && (bloqueo == nil || marcada)
        Button { marcar(!marcada) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                RoundedRectangle(cornerRadius: 4).fill(marcada ? Color.accion : .velo)
                    .strokeBorder(marcada ? .clear : Color.bordeControl, lineWidth: 1)
                    .frame(width: 18, height: 18)
                    .overlay { if marcada { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(Color.sobreAccion) } }
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 4 }
                    .opacity(activa ? 1 : Medida.apagado)
                VStack(alignment: .leading, spacing: 2) {
                    Text(titulo).font(Tipo.texto(15, peso: 450)).foregroundStyle(activa || !isEnabled ? Color.hueso : .huesoSuave)
                    if !nota.isEmpty { Text(nota).meta() }
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!activa)
        .accessibilityRepresentation {
            Toggle(isOn: Binding(get: { marcada }, set: marcar)) { Text(titulo); Text(nota) }.toggleStyle(.checkbox).disabled(!activa)
        }
    }
}

/// What few people need, folded.
struct Plegable<Contenido: View>: View {
    let titulo: String
    @State var abierto = false
    @ViewBuilder let contenido: Contenido

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { abierto.toggle() } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).rotationEffect(.degrees(abierto ? 90 : 0))
                    Text(titulo).font(Tipo.texto(14, peso: 600))
                }
                .foregroundStyle(Color.hueso).frame(minHeight: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(abierto ? "Desplegado" : "Plegado")
            if abierto { contenido }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A sheet that asks for something. It stays open, with the reason, when that fails.
struct Hoja<Contenido: View, Botones: View>: View {
    let titulo: String
    var texto: String?
    var fallo: String?
    @ViewBuilder let contenido: Contenido
    @ViewBuilder let botones: Botones

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(titulo).font(Tipo.texto(18, peso: 600)).foregroundStyle(Color.hueso)
                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            if let texto { Text(texto).font(Tipo.cuerpo).foregroundStyle(Color.huesoSuave).fixedSize(horizontal: false, vertical: true) }
            contenido
            if let fallo { FraseFallo(texto: fallo) }
            HStack(spacing: 8) { Spacer(minLength: 0); botones }.padding(.top, 4)
        }
        .padding(22)
        .frame(width: 460, alignment: .leading)
        .background(Color.piedraAlta)
        .tint(.hueso)
        .onChange(of: fallo) { _, f in if let f { AccessibilityNotification.Announcement(f).post() } }
    }
}

/// A password's box under its name.
struct CampoSecreto: View {
    let titulo: String
    @Binding var texto: String
    var pista: String?
    var error: String?
    var enfocada = false
    let alAceptar: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(titulo).font(Tipo.etiqueta).foregroundStyle(Color.hueso).accessibilityHidden(true)
            Caja(titulo: titulo, texto: $texto, error: error, secreto: true, alAceptar: alAceptar, enfocada: enfocada)
            if let error { FraseFallo(texto: error) }
            if let pista { Text(pista).meta() }
        }
    }
}

/// One's own new password, twice: who mistypes it cannot set it again alone.
struct ContrasenaNueva: View {
    @Binding var nueva: String
    @Binding var repetida: String
    var enfocada = false
    let alAceptar: () -> Void

    var body: some View {
        CampoSecreto(titulo: "Contraseña nueva", texto: $nueva, pista: "8 caracteres o más.", enfocada: enfocada, alAceptar: alAceptar)
        CampoSecreto(titulo: "Repite la nueva", texto: $repetida, error: nueva.hasPrefix(repetida) ? nil : "No es igual que la nueva.", alAceptar: alAceptar)
    }
}

/// Asks for one text (a password, a name to confirm) and does something with it. The text goes when
/// the sheet does.
struct HojaTexto: View {
    let titulo: String
    var texto: String?
    let etiqueta: String
    var pista: String?
    var secreto = false
    let boton: String
    let vale: (String) -> Bool
    /// The reason it failed; nil, done.
    let hacer: (String) async -> String?
    @State private var escrito = ""
    @State private var fallo: String?
    @State private var trabajando = false
    @Environment(\.dismiss) private var cerrar

    var body: some View {
        Hoja(titulo: titulo, texto: texto, fallo: fallo) {
            VStack(alignment: .leading, spacing: 6) {
                Text(etiqueta).font(Tipo.etiqueta).foregroundStyle(Color.hueso).accessibilityHidden(true)
                Caja(titulo: etiqueta, texto: $escrito, secreto: secreto, alAceptar: aceptar)
                if let pista { Text(pista).meta() }
            }
        } botones: {
            Button("Cancelar", role: .cancel) { cerrar() }.buttonStyle(Pildora(pequena: true)).keyboardShortcut(.cancelAction).disabled(trabajando)
            Button(boton, action: aceptar).buttonStyle(Pildora(variante: .principal, pequena: true, ocupado: trabajando))
                .disabled(trabajando || !vale(escrito))
        }
        .interactiveDismissDisabled(trabajando)
        .onDisappear { escrito = "" }
    }

    private func aceptar() {
        guard vale(escrito), !trabajando else { return }
        let valor = escrito
        if secreto { escrito = "" }
        (trabajando, fallo) = (true, nil)
        Task {
            fallo = await hacer(valor)
            trabajando = false
            if fallo == nil { cerrar() }
        }
    }
}

/// A new device key, the only time it can be seen.
struct HojaClave: View {
    let clave: ClaveNueva
    @State private var copiada = false
    @Environment(\.dismiss) private var cerrar

    var body: some View {
        Hoja(titulo: "La clave de «\(clave.name)»",
             texto: "Cópiala ahora: no se volverá a ver. El dispositivo la necesita para entrar; si la pierdes, cámbiala.") {
            Text(clave.client_key).font(.system(size: 13, design: .monospaced)).foregroundStyle(Color.hueso)
                .fixedSize(horizontal: false, vertical: true)
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.noche))
                // The key itself is not for reading aloud.
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Clave nueva. Usa el botón Copiar.")
        } botones: {
            Button(copiada ? "Copiada" : "Copiar") {
                let p = NSPasteboard.general
                p.clearContents()
                p.setString(clave.client_key, forType: .string)
                // Clipboard managers that respect it do not keep it.
                p.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
                copiada = true
                AccessibilityNotification.Announcement("Clave copiada").post()
            }
            .buttonStyle(Pildora(pequena: true))
            Button("Ya la tengo") { cerrar() }.buttonStyle(Pildora(variante: .principal, pequena: true))
        }
        .interactiveDismissDisabled()
    }
}

/// Devices strung on one line: whole and bone, there; dashed and faint, not.
struct LineaAparatos: View {
    struct Uno: Identifiable { let id, nombre: String; let tipo: String?; let conectado: Bool }
    let aparatos: [Uno]
    var conNombres = true

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(aparatos.prefix(7)) { a in
                VStack(spacing: 6) {
                    DibujoDispositivo(tipo: a.nombre.localizedCaseInsensitiveContains("teléfono") ? "tel" : a.tipo)
                        .stroke(a.conectado ? Color.hueso : .huesoTenue,
                                style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round, dash: a.conectado ? [] : [5, 5]))
                        .frame(height: 60)
                        .clipped()
                    if conNombres {
                        Text(a.nombre).font(Tipo.texto(12, peso: 550)).foregroundStyle(a.conectado ? Color.hueso : .huesoTenue)
                            .lineLimit(2).multilineTextAlignment(.center).padding(.horizontal, 6).help(a.nombre)
                    }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.top, 14).padding(.bottom, 10)
        .background(RoundedRectangle(cornerRadius: Medida.radioBloque).fill(Color.vidrioFino))
        .clipShape(RoundedRectangle(cornerRadius: Medida.radioBloque))
        .overlay(RoundedRectangle(cornerRadius: Medida.radioBloque).strokeBorder(Color.veta, lineWidth: 1))
        // The list below says the same in words.
        .accessibilityHidden(true)
    }
}

/// The prototype's outlines, in a 90 × 66 box on a floor that reaches both edges.
struct DibujoDispositivo: Shape {
    let tipo: String?

    private static let trazos: [String: String] = [
        // A device whose type is not known: only its body.
        "otro": "M 0 58 H 24 Q 28 58 28 54 V 28 Q 28 24 32 24 H 58 Q 62 24 62 28 V 54 Q 62 58 66 58 H 90",
        "app": "M 0 58 H 18 Q 22 58 22 54 V 26 Q 22 22 26 22 H 64 Q 68 22 68 26 V 54 Q 68 58 72 58 H 90 M 22 52 H 68",
        "tel": "M 0 58 H 28 Q 32 58 32 54 V 18 Q 32 14 36 14 H 54 Q 58 14 58 18 V 54 Q 58 58 62 58 H 90 M 42 52 H 48",
        "esp32": "M 0 58 H 24 Q 28 58 28 54 V 30 Q 28 26 32 26 H 58 Q 62 26 62 30 V 54 Q 62 58 66 58 H 90 O 45 41 7",
        "screen": "M 0 58 H 28 Q 36 58 36 50 H 14 Q 10 50 10 46 V 20 Q 10 16 14 16 H 76 Q 80 16 80 20 V 46 Q 80 50 76 50 H 54 Q 54 58 62 58 H 90",
        "ha": "M 0 58 H 20 V 34 L 45 14 L 70 34 V 58 H 90 M 39 58 V 44 H 51 V 58",
        "web": "M 0 58 H 14 Q 18 58 18 54 V 22 Q 18 18 22 18 H 68 Q 72 18 72 22 V 54 Q 72 58 76 58 H 90 M 18 28 H 72",
    ]

    nonisolated func path(in r: CGRect) -> Path {
        let e = r.height / 66, x0 = r.midX - 45 * e, suelo = 58 * e
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: suelo)); p.addLine(to: CGPoint(x: x0, y: suelo))
        p.move(to: CGPoint(x: x0 + 90 * e, y: suelo)); p.addLine(to: CGPoint(x: r.maxX, y: suelo))
        var t = (Self.trazos[tipo ?? ""] ?? Self.trazos["app"] ?? "").split(separator: " ")[...]
        var aqui = CGPoint.zero
        func n() -> CGFloat { t.popFirst().flatMap { Double($0) } ?? 0 }
        func en(_ q: CGPoint) -> CGPoint { CGPoint(x: x0 + q.x * e, y: q.y * e) }
        while let orden = t.popFirst() {
            switch orden {
            case "M": aqui = CGPoint(x: n(), y: n()); p.move(to: en(aqui))
            case "H": aqui.x = n(); p.addLine(to: en(aqui))
            case "V": aqui.y = n(); p.addLine(to: en(aqui))
            case "L": aqui = CGPoint(x: n(), y: n()); p.addLine(to: en(aqui))
            case "Q":
                let c = CGPoint(x: n(), y: n())
                aqui = CGPoint(x: n(), y: n())
                p.addQuadCurve(to: en(aqui), control: en(c))
            default: // «O x y r»: a circle
                let c = en(CGPoint(x: n(), y: n())), radio = n() * e
                p.addEllipse(in: CGRect(x: c.x - radio, y: c.y - radio, width: 2 * radio, height: 2 * radio))
            }
        }
        return p
    }
}
