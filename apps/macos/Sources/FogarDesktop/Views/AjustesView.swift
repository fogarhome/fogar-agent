import SwiftUI

/// The pages of Ajustes, in the order of its list: about the person, this Mac, and the whole home.
enum ApartadoAjustes: String, CaseIterable, Identifiable {
    case cuenta, agentes, vocabulario, dispositivos
    case general, dictado, conexion
    case personas, todos, voz, orquestador, hora
    var id: Self { self }

    enum Grupo: String, CaseIterable, Identifiable {
        case tu = "Tú", mac = "Este Mac", fogar = "Fogar"
        var id: Self { self }
    }

    var grupo: Grupo {
        switch self {
        case .cuenta, .agentes, .vocabulario, .dispositivos: .tu
        case .general, .dictado, .conexion: .mac
        case .personas, .todos, .voz, .orquestador, .hora: .fogar
        }
    }

    var titulo: String {
        switch self {
        case .cuenta: "Cuenta"
        case .agentes: "Agentes"
        case .vocabulario: "Mi vocabulario"
        case .dispositivos: "Dispositivos"
        case .general: "General"
        case .dictado: "Dictado"
        case .conexion: "Conexión"
        case .personas: "Personas"
        case .todos: "Dispositivos de todos"
        case .voz: "Voz"
        case .orquestador: "Orquestador"
        case .hora: "Zona horaria"
        }
    }

    var icono: String {
        switch self {
        case .cuenta: "person.crop.circle"
        case .agentes: "person"
        case .vocabulario: "book"
        case .dispositivos, .todos: "macbook.and.iphone"
        case .general: "slider.horizontal.3"
        case .dictado: "mic"
        case .conexion: "point.3.connected.trianglepath.dotted"
        case .personas: "person.2"
        case .voz: "speaker.wave.2"
        case .orquestador: "circle.hexagongrid"
        case .hora: "clock"
        }
    }

    /// What the account needs to use it (`WireAccount.permissions`); `nil`, nothing. What belongs
    /// to the whole home is hidden without it; the person's own pages say why they are empty.
    var permiso: String? {
        switch self {
        case .personas: "people"
        case .todos: "devices"
        case .voz, .orquestador, .hora: "settings"
        default: nil
        }
    }

    /// The page above (-1) or below (1) in the list; nil at its ends.
    static func vecino(de a: Self, _ paso: Int, en visibles: [Self]) -> Self? {
        visibles.firstIndex(of: a).flatMap { visibles.indices.contains($0 + paso) ? visibles[$0 + paso] : nil }
    }

    /// The page to show: General instead of one that a known account may not use, or with nobody
    /// signed in. While the account is not known it stays, with what was being typed.
    func mostrado(permisos: [String]?, sinSesion: Bool) -> Self {
        guard let permiso else { return self }
        return !sinSesion && permisos?.contains(permiso) != false ? self : .general
    }

    static func visibles(_ puede: (String) -> Bool) -> [Self] { allCases.filter { $0.permiso.map(puede) ?? true } }
}

/// Ajustes: its pages in a list on the left, in the main window only (the strip or ⌘,). It opens
/// where the person left it.
struct AjustesView: View {
    @Environment(Navegacion.self) private var nav
    @Environment(AgentLink.self) private var link
    @Environment(ServicioAgente.self) private var servicio
    @FocusState private var enLista: Bool

    var body: some View {
        let _ = cuerpo("AjustesView")
        // Another one shown does not forget where the person was.
        let apartado = nav.apartado.mostrado(permisos: link.state.status?.account?.permissions, sinSesion: AgentLink.sinSesion(link.state))
        let visibles = ApartadoAjustes.visibles { link.puede($0) || $0 == apartado.permiso }
        MarcoSeccion(titulo: "Ajustes") {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(ApartadoAjustes.Grupo.allCases) { g in
                        let suyos = visibles.filter { $0.grupo == g }
                        if !suyos.isEmpty {
                            Text(g.rawValue).font(Tipo.texto(12, peso: 550)).foregroundStyle(Color.huesoSuave)
                                .accessibilityAddTraits(.isHeader)
                                .padding(.leading, 10).padding(.top, g == .tu ? 4 : 18).padding(.bottom, 4)
                            ForEach(suyos) { a in
                                FilaLista(titulo: a.titulo, icono: a.icono, activa: a == apartado, foco: enLista, fallo: a == .conexion ? Textos.noArrancaSolo(servicio.estado) : nil) {
                                    enLista = true
                                    nav.ir(.ajustes, a)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 10).padding(.bottom, 16)
                // ↑ and ↓ as in a native list, without the system's keyboard navigation turned on.
                .focusable(interactions: .edit).focusEffectDisabled().focused($enLista)
                .onMoveCommand { d in
                    guard d == .up || d == .down, let a = ApartadoAjustes.vecino(de: apartado, d == .up ? -1 : 1, en: visibles) else { return }
                    nav.ir(.ajustes, a)
                }
            }
        } contenido: {
            pagina(apartado).id(apartado)
        }
        .tint(.hueso)
    }

    @ViewBuilder private func pagina(_ a: ApartadoAjustes) -> some View {
        switch a {
        case .cuenta: AjustesCuenta()
        case .agentes: AjustesAgentes()
        case .vocabulario: AjustesMiVocabulario()
        case .dispositivos: AjustesMisDispositivos()
        case .general: Pagina(titulo: a.titulo) { AjustesGeneral() }
        case .dictado: Pagina(titulo: a.titulo) { AjustesDictado() }
        case .conexion: AjustesConexion()
        case .personas: AjustesPersonas()
        case .todos: AjustesDispositivosTodos()
        case .voz: AjustesVozHogar()
        case .orquestador: AjustesOrquestador()
        case .hora: AjustesHora()
        }
    }
}

/// A row of a section's list.
struct FilaLista: View {
    let titulo: String
    let icono: String
    let activa: Bool
    /// The keyboard is in the list: shown on its active row.
    var foco = false
    /// What fails in it, marked on the row and said to VoiceOver.
    var fallo: String?
    let abrir: () -> Void
    @State private var hover = false

    var body: some View {
        let _ = cuerpo("FilaLista")
        Button(action: abrir) {
            HStack(spacing: 10) {
                Image(systemName: icono).font(.system(size: 14, weight: .medium)).frame(width: 20)
                Text(titulo).font(Tipo.texto(14, peso: 550)).lineLimit(1)
                Spacer(minLength: 0)
                if fallo != nil { EstadoIcono(tono: .bad, tam: 12) }
            }
            .foregroundStyle(activa || hover ? Color.hueso : .huesoSuave)
            .padding(.horizontal, 10).frame(height: 32)
            .background(RoundedRectangle(cornerRadius: Medida.radioNodo).fill(activa ? Color.veloAlto : hover ? .velo : .clear))
            .overlay { if activa, foco { RoundedRectangle(cornerRadius: Medida.radioNodo).strokeBorder(Color.huesoSuave, lineWidth: 2) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(fallo ?? "")
        .accessibilityValue(fallo ?? "")
        .accessibilityAddTraits(activa ? .isSelected : [])
    }
}
