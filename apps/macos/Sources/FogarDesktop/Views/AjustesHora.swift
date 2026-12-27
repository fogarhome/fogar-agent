import FogarWire
import SwiftUI

/// The home's hour (`home`, `home_update`). Lives as long as its page.
@Observable
final class HoraHogar {
    /// `nil` inside: the home never chose one.
    private(set) var guardada: String??
    var elegida = TimeZone.current.identifier
    private(set) var falloCarga: String?
    private(set) var error: String?
    private(set) var guardando = false
    private(set) var hecho = false
    @ObservationIgnored private let pasarela: Pasarela

    init(_ p: Pasarela) { pasarela = p }

    private nonisolated struct Hogar: Decodable { let timezone: String? }

    /// Without one saved, this Mac's is only a proposal: it is saved when the person says so.
    var hayCambios: Bool { guardada.map { $0 != elegida } ?? false }

    var esPropuesta: Bool { guardada == .some(nil) && elegida == TimeZone.current.identifier }

    func cargar() async {
        guard !guardando else { return }
        falloCarga = nil
        do {
            let z = try await pasarela.leer(Hogar.self, .home).timezone
            // Read again under a choice not saved yet, that choice stays.
            let mia = hayCambios && !esPropuesta
            guardada = .some(z)
            if !mia { elegida = z ?? TimeZone.current.identifier }
        } catch { falloCarga = error.texto }
    }

    func descartar() {
        elegida = (guardada ?? nil) ?? TimeZone.current.identifier
        error = nil
    }

    func guardar() async {
        guard !guardando else { return }
        let z = elegida
        guardando = true
        error = nil
        hecho = false
        defer { guardando = false }
        do {
            try await pasarela.pedir(.homeUpdate, cuerpo: ["timezone": z])
            guardada = z
            hecho = true
        } catch {
            if case .rechazado(_, "invalid_timezone") = error { self.error = "Fogar no conoce esa zona horaria. Elige otra." } else { self.error = error.texto }
            // Without an answer it may be saved all the same: look.
            if error.incierta, let ahora = try? await pasarela.leer(Hogar.self, .home).timezone, ahora == z {
                (guardada, hecho, self.error) = (z, true, nil)
            }
        }
    }
}

/// The time zones a person can look for, in Spanish.
nonisolated enum ZonaHoraria {
    private static let es = Locale(identifier: "es_ES")

    /// «Madrid», «Buenos Aires (Argentina)»: the zone's own city.
    static func nombre(_ id: String) -> String {
        guard id.contains("/") else { return id }
        return id.split(separator: "/").dropFirst().reversed().joined(separator: ", ").replacingOccurrences(of: "_", with: " ")
    }

    static func region(_ id: String) -> String {
        switch id.split(separator: "/").first {
        case "Europe": "Europa"
        case "America": "América"
        case "Asia": "Asia"
        case "Africa": "África"
        case "Atlantic": "Atlántico"
        case "Pacific": "Pacífico"
        case "Indian": "Índico"
        case "Australia": "Australia"
        case "Antarctica", "Arctic": "Zonas polares"
        default: ""
        }
    }

    /// The saved one is always there, known to this Mac or not.
    static func buscar(_ texto: String, con guardada: String) -> [String] {
        let todas = Set(TimeZone.knownTimeZoneIdentifiers + [guardada]).sorted { nombre($0).compare(nombre($1), locale: es) == .orderedAscending }
        let q = texto.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return todas }
        return todas.filter { id in
            let hora = TimeZone(identifier: id)?.localizedName(for: .generic, locale: es) ?? ""
            return [nombre(id), region(id), hora].contains { $0.range(of: q, options: [.caseInsensitive, .diacriticInsensitive], locale: es) != nil }
        }
    }

    static func hora(_ id: String, _ ahora: Date) -> String? {
        guard let z = TimeZone(identifier: id) else { return nil }
        var f = Date.FormatStyle(locale: es, timeZone: z)
        f = f.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)
        return ahora.formatted(f)
    }
}

/// Zona horaria: the hour the whole home lives by.
struct AjustesHora: View {
    @Environment(AgentLink.self) private var link
    @State private var hora: HoraHogar?
    @State private var eligiendo = false

    var body: some View {
        Pagina(titulo: "Zona horaria") {
            Text("Con esta hora suenan los recordatorios y empieza el día de las conversaciones.").entrada()
            if let hora, hora.guardada != nil {
                Grupo {
                    TimelineView(.everyMinute) { t in
                        FilaAjuste(titulo: "Zona horaria de la casa", detalle: detalle(hora.elegida, sinGuardar: hora.esPropuesta, t.date)) {
                            Button { eligiendo = true } label: { EtiquetaDesplegable(texto: ZonaHoraria.nombre(hora.elegida)) }
                                .buttonStyle(Pildora(pequena: true))
                                .disabled(hora.guardando)
                                .accessibilityLabel("Zona horaria de la casa").accessibilityValue(ZonaHoraria.nombre(hora.elegida))
                                .popover(isPresented: $eligiendo, arrowEdge: .bottom) {
                                    BuscaZona(elegida: hora.elegida) { hora.elegida = $0; eligiendo = false }
                                }
                        }
                    }
                }
                if hora.hecho, !hora.hayCambios { Text("Guardado.").meta().padding(.leading, 16) }
            } else if let f = hora?.falloCarga {
                Reintento(texto: f) { await hora?.cargar() }
            } else {
                Text("Leyendo la zona horaria…").meta()
            }
        }
        .barraGuardar(hora?.hayCambios ?? false, guardando: hora?.guardando ?? false, fallo: hora?.error,
                      guardar: { Task { await hora?.guardar() } }, descartar: hora?.esPropuesta == true ? nil : { hora?.descartar() })
        // This Mac's zone, only proposed, is nothing of theirs to lose.
        .declaraSinGuardar(hora.map { $0.hayCambios && !$0.esPropuesta } ?? false)
        .task {
            let h = HoraHogar(link.pasarela)
            hora = h
            await h.cargar()
        }
        .onChange(of: link.state.status?.phase == .ready) { _, si in if si { Task { await hora?.cargar() } } }
    }

    private func detalle(_ id: String, sinGuardar: Bool, _ ahora: Date) -> String {
        let alli = ZonaHoraria.hora(id, ahora).map { "Allí son las \($0)." } ?? "Este Mac no conoce esa zona."
        return sinGuardar ? "Aún no hay ninguna guardada: esta es la de tu Mac. \(alli)" : alli
    }
}

private struct BuscaZona: View {
    let elegida: String
    let elegir: (String) -> Void
    @State private var texto = ""

    var body: some View {
        let zonas = ZonaHoraria.buscar(texto, con: elegida)
        VStack(spacing: 8) {
            Caja(titulo: "Buscar una ciudad o un país", texto: $texto, ejemplo: "Buscar una ciudad o un país") { if let z = zonas.first { elegir(z) } }
            ScrollViewReader { lector in
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(zonas, id: \.self) { z in
                            Button { elegir(z) } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).opacity(z == elegida ? 1 : 0)
                                    Text(ZonaHoraria.nombre(z)).font(Tipo.texto(14)).foregroundStyle(Color.hueso)
                                    Spacer(minLength: 8)
                                    Text(ZonaHoraria.region(z)).meta()
                                }
                                .lineLimit(1).padding(.horizontal, 8).frame(height: 30).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(z == elegida ? .isSelected : [])
                        }
                    }
                }
                .onAppear { lector.scrollTo(elegida, anchor: .center) }
            }
            .overlay { if zonas.isEmpty { Text("Ninguna con ese nombre.").meta() } }
        }
        .padding(12)
        .frame(width: 330, height: 340)
        .background(Color.piedra)
    }
}
