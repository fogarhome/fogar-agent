import FogarWire
import SwiftUI

struct AjustesConexion: View {
    var body: some View {
        Pagina(titulo: "Conexión") {
            EstadoView()
            AjustesAgente()
        }
    }
}
