import SwiftUI

/// A section with a list on its left that hides (⌃⌘S), as Chats has: Ajustes, Casa, Actividad.
struct MarcoSeccion<Lista: View, Contenido: View>: View {
    let titulo: String
    var ancho: CGFloat = 240
    @ViewBuilder let lista: Lista
    @ViewBuilder let contenido: Contenido
    @Environment(Navegacion.self) private var nav
    @Environment(\.accessibilityReduceMotion) private var reduce

    var body: some View {
        HStack(spacing: 0) {
            if nav.columna {
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text(titulo).titularFogar(18).lineLimit(1).fixedSize()
                            Spacer(minLength: 8)
                            BotonColumna()
                        }
                        .padding(.leading, 20).padding(.trailing, 10)
                        .frame(height: RootView.cabecera)
                        .background(ArrastraVentana())
                        lista
                        Spacer(minLength: 0)
                    }
                    .frame(width: ancho)
                    Rectangle().fill(Color.velo).frame(width: 1)
                }
                .background(Color.columna)
                .transition(.move(edge: .leading))
            }
            contenido.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .animation(reduce ? nil : .easeOut(duration: Medida.base), value: nav.columna)
        .clipped()
        .navigationTitle(titulo)
    }
}

/// A page: its title on the window's top band, with what it can do and the window's pills, and its
/// content scrolling under it. `volver`: a page inside another says where it goes back to.
struct Pagina<Acciones: View, Contenido: View>: View {
    let titulo: String
    var volver: (titulo: String, accion: () -> Void)?
    var maximo: CGFloat = 760
    @ViewBuilder let acciones: Acciones
    @ViewBuilder let contenido: Contenido

    var body: some View {
        VStack(spacing: 0) {
            CabeceraPagina(titulo: titulo, volver: volver) { acciones.fixedSize() }
            ScrollView {
                VStack(alignment: .leading, spacing: 24) { contenido }
                    .frame(maxWidth: maximo, alignment: .leading)
                    .padding(.horizontal, 28).padding(.top, 16).padding(.bottom, 32)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// A page's top band, alone for a page that scrolls in its own way.
struct CabeceraPagina<Acciones: View>: View {
    let titulo: String
    var volver: (titulo: String, accion: () -> Void)?
    @ViewBuilder let acciones: Acciones
    @Environment(Navegacion.self) private var nav

    var body: some View {
        HStack(spacing: 8) {
            if !nav.columna { BotonColumna() }
            if let volver {
                Button(action: volver.accion) { Label("Volver a \(volver.titulo)", systemImage: "chevron.left") }
                    .buttonStyle(BotonIcono())
                    .keyboardShortcut("[", modifiers: .command)
                    .help("Volver a \(volver.titulo) (⌘[)")
            }
            Text(titulo).titularFogar(24).lineLimit(1).minimumScaleFactor(0.7).help(titulo)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 12)
            acciones
            PildorasVentana()
        }
        .padding(.leading, nav.columna && volver == nil ? 28 : 14)
        .padding(.trailing, 20)
        .frame(height: RootView.cabecera)
        .background(ArrastraVentana())
    }
}

extension Pagina where Acciones == EmptyView {
    init(titulo: String, volver: (titulo: String, accion: () -> Void)? = nil, maximo: CGFloat = 760, @ViewBuilder contenido: () -> Contenido) {
        self.init(titulo: titulo, volver: volver, maximo: maximo, acciones: { EmptyView() }, contenido: contenido)
    }
}
