import SwiftUI

/// Every device, by families, with a search. Settings and diagnostics go at the end, one line each.
struct TodosCasa: View {
    @Environment(Casa.self) private var casa
    @State private var busca = ""
    @State private var clasifica = false
    @State private var arriba = true
    @FocusState private var enBusca: Bool

    var body: some View {
        let sin = casa.gestiona ? casa.sinClasificar : []
        Pagina(titulo: "Todos los aparatos", maximo: .infinity) { if arriba { campo } } contenido: {
            ConAncho { ancho in
                let q = Dibujo.plano(busca.trimmingCharacters(in: .whitespaces))
                let piezas = Self.piezas(casa, q: q, ancho: ancho)
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 14) {
                        if arriba { Text("Por familias, con todo lo que se puede tocar").font(Tipo.texto(15)).suave().lineLimit(1) } else { campo }
                        Spacer(minLength: 0)
                        if !sin.isEmpty {
                            Button { clasifica.toggle() } label: { Label("Sin clasificar · \(sin.count)", systemImage: "questionmark.circle") }
                                .buttonStyle(PildoraCasa(activo: clasifica)).accessibilityAddTraits(clasifica ? .isSelected : [])
                                .help(clasifica ? "Volver a todos los aparatos" : "Los aparatos que Fogar no sabe qué hacen")
                        }
                    }
                    .frame(minHeight: 28).padding(.top, arriba ? -14 : -10)
                    AvisoCasa()
                    if clasifica, !sin.isEmpty { SinClasificar(aparatos: sin.filter { q.isEmpty || Self.sale($0, q, sala: casa.sala($0) ?? "") }) } else { todos(q, piezas, ancho) }
                }
                .frame(width: ancho, alignment: .leading)
            }
        }
        .modifier(SitioAcciones(caben: 720, arriba: $arriba))
        .onChange(of: sin.isEmpty) { _, vacio in if vacio { clasifica = false } }
        .avisoFlotante()
    }

    @ViewBuilder private func todos(_ q: String, _ piezas: [PiezaCasa], _ ancho: CGFloat) -> some View {
        Escenas(q: q, ancho: ancho)
        ListaPiezas(piezas: piezas, ancho: ancho).opacity(casa.vieja ? 0.5 : 1).saturation(casa.vieja ? 0.35 : 1)
        if piezas.isEmpty, !q.isEmpty, Escenas.lista(casa, q).isEmpty {
            Text("Nada con «\(busca.trimmingCharacters(in: .whitespaces))» en los nombres ni en las habitaciones.").suave()
        }
        if q.isEmpty, casa.gestiona { AjustesSueltos() }
    }

    private static func sale(_ a: Aparato, _ q: String, sala: String) -> Bool { [a.nombre, sala, familia(a).titulo].contains { Dibujo.plano($0).contains(q) } }

    private static func familia(_ a: Aparato) -> Dibujo.Familia { a.menor ? .ajustes : a.dibujo.familia }

    /// Reads only what lays out the page, never a state: a reading does not lay it out again.
    static func piezas(_ casa: Casa, q: String, ancho: CGFloat) -> [PiezaCasa] {
        var por: [Dibujo.Familia: [(a: Aparato, orden: Int)]] = [:]
        for s in casa.estancias {
            for a in s.todos.compactMap(casa.aparato) where q.isEmpty || Self.sale(a, q, sala: s.nombre) {
                por[familia(a), default: []].append((a, a.dibujo.orden))
            }
        }
        return Dibujo.Familia.allCases.flatMap { f -> [PiezaCasa] in
            // Alike together, and room by room among them.
            guard let l = por[f]?.enumerated().sorted(by: { ($0.element.orden, $0.offset) < ($1.element.orden, $1.offset) }).map(\.element.a.id) else { return [] }
            return [.familia(f)] + (f == .ajustes ? l.map { .linea($0) } : PiezaCasa.de(l, casa: casa, ancho: ancho, iguales: true))
        }
    }

    private var campo: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .medium)).foregroundStyle(Color.huesoTenue)
            TextField("Buscar aparato", text: $busca).textFieldStyle(.plain).font(Tipo.texto(14)).foregroundStyle(Color.hueso).focused($enBusca)
                .onKeyPress(.escape) { if busca.isEmpty { return .ignored }; busca = ""; return .handled }
            if !busca.isEmpty {
                Button { busca = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Color.huesoTenue) }.buttonStyle(.plain).accessibilityLabel("Borrar la búsqueda")
            }
        }
        .padding(.horizontal, 11).frame(width: 210, height: 32)
        .background(RoundedRectangle(cornerRadius: Medida.radioChip).fill(Color.noche))
        .overlay { RoundedRectangle(cornerRadius: Medida.radioChip).strokeBorder(enBusca ? Color.hueso : .bordeControl, lineWidth: enBusca ? 2 : 1) }
        .background { Button("Buscar aparato") { enBusca = true }.keyboardShortcut("f", modifiers: .command).opacity(0).accessibilityHidden(true) }
    }
}
