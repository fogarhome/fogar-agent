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

    static func visibles(_ puede: (String) -> Bool) -> [Self] { allCases.filter { $0.permiso.map(puede) ?? true } }
}

/// Ajustes: its pages in a list on the left, in the main window only (the strip or ⌘,). It opens
/// where the person left it.
struct AjustesView: View {
    @Environment(Navegacion.self) private var nav
    @Environment(AgentLink.self) private var link

    var body: some View {
        let visibles = ApartadoAjustes.visibles(link.puede)
        // A page the account may no longer use: General, without forgetting where the person was.
        let apartado = visibles.contains(nav.apartado) ? nav.apartado : .general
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
                                FilaLista(titulo: a.titulo, icono: a.icono, activa: a == apartado) { nav.ir(.ajustes, a) }
                            }
                        }
                    }
                }
                .padding(.horizontal, 10).padding(.bottom, 16)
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
    let abrir: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: abrir) {
            HStack(spacing: 10) {
                Image(systemName: icono).font(.system(size: 14, weight: .medium)).frame(width: 20)
                Text(titulo).font(Tipo.texto(14, peso: 550)).lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(activa || hover ? Color.hueso : .huesoSuave)
            .padding(.horizontal, 10).frame(height: 32)
            .background(RoundedRectangle(cornerRadius: Medida.radioNodo).fill(activa ? Color.veloAlto : hover ? .velo : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityAddTraits(activa ? .isSelected : [])
    }
}
