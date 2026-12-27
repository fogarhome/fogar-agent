import SwiftUI

/// Every device, room by room, with a search. Settings and diagnostics go at the end of each room,
/// one line each.
struct TodosCasa: View {
    @Environment(Casa.self) private var casa
    @State private var busca = ""
    @FocusState private var enBusca: Bool

    var body: some View {
        Pagina(titulo: "Todos los aparatos", maximo: .infinity) {
            ConAncho { ancho in
                let q = Dibujo.plano(busca.trimmingCharacters(in: .whitespaces))
                let piezas = Self.piezas(casa, q: q, ancho: ancho)
                VStack(alignment: .leading, spacing: 14) {
                    campo
                    AvisoCasa()
                    if q.isEmpty { Escenas(ancho: ancho) }
                    ListaPiezas(piezas: piezas, ancho: ancho).opacity(casa.vieja ? 0.5 : 1).saturation(casa.vieja ? 0.35 : 1)
                    if piezas.isEmpty, !q.isEmpty {
                        Text("Nada con «\(busca.trimmingCharacters(in: .whitespaces))» en los nombres ni en las habitaciones.").suave()
                    }
                }
                .frame(width: ancho, alignment: .leading)
            }
        }
        .avisoFlotante()
    }

    static func piezas(_ casa: Casa, q: String, ancho: CGFloat) -> [PiezaCasa] {
        casa.estancias.flatMap { s -> [PiezaCasa] in
            let sala = Dibujo.plano(s.nombre).contains(q)
            let l = s.todos.compactMap(casa.aparato).filter {
                q.isEmpty || sala || Dibujo.plano($0.real.nombre).contains(q) || Dibujo.plano($0.dibujo.familia.titulo).contains(q)
            }
            guard !l.isEmpty else { return [] }
            let menores = l.filter { $0.real.categoria != nil || $0.real.oculta }
            let fichas = l.filter { $0.real.categoria == nil && !$0.real.oculta }
            return [.cabecera(sala: s.id)] + PiezaCasa.de(fichas.map(\.id), casa: casa, ancho: ancho)
                + (menores.isEmpty ? [] : [.familia(sala: s.id, "Ajustes y diagnóstico")] + menores.map { .linea($0.id) })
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
        .padding(.horizontal, 11).frame(maxWidth: 320).frame(height: 34)
        .background(RoundedRectangle(cornerRadius: Medida.radioChip).fill(Color.noche))
        .overlay { RoundedRectangle(cornerRadius: Medida.radioChip).strokeBorder(enBusca ? Color.hueso : .bordeControl, lineWidth: enBusca ? 2 : 1) }
        .background { Button("Buscar aparato") { enBusca = true }.keyboardShortcut("f", modifiers: .command).opacity(0).accessibilityHidden(true) }
    }
}
