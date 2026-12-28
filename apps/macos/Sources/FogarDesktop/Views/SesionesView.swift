import FogarWire
import SwiftUI

/// The sessions the gateway remembers, by how they ended; each opens its turns where it is.
struct PaginaSesiones: View {
    let nombres: NombresAparatos?
    let volver: () -> Void
    @Environment(AgentLink.self) private var link
    @Environment(Conversacion.self) private var conv
    @Environment(\.ventanaVisible) private var visible
    @State private var modelo: Sesiones?
    @State private var elegido: FiltroSesiones?
    @State private var abierta: String?

    var body: some View {
        let _ = cuerpo("PaginaSesiones")
        Pagina(titulo: "Sesiones", volver: ("Conexión", volver)) {
            if let modelo, let todas = modelo.lista {
                let filtro = elegido ?? (modelo.cuantas(.active) > 0 ? .active : .todas)
                let filas = todas.filter(filtro.deja)
                VStack(alignment: .leading, spacing: 4) {
                    Text(Textos.resumenSesiones(abiertas: modelo.cuantas(.active), conError: modelo.cuantas(.error), total: todas.count)).font(Tipo.cuerpo).foregroundStyle(Color.hueso)
                    Text("Se guardan hasta 100, hasta que se reinicia el gateway.").meta()
                }
                if let f = modelo.fallo { FraseFallo(texto: "\(f) Esto es lo último que se leyó.") }
                filtros(modelo, filtro)
                Grupo {
                    if filas.isEmpty { Text("No hay sesiones aquí.").font(Tipo.cuerpo).foregroundStyle(Color.huesoSuave).modifier(EnFila()) } else {
                        ColumnasGuardada { Text("Dispositivo") } empezo: { Text("Empezó") } turnos: { Text("Turnos") } ultimo: { Text("Último turno") }
                            .font(Tipo.texto(12, peso: 550)).foregroundStyle(Color.huesoSuave)
                            .padding(.horizontal, 16).padding(.vertical, 8).accessibilityHidden(true)
                        LazyVStack(spacing: 0) {
                            ForEach(filas) { s in
                                Separador()
                                FilaGuardada(sesion: s, nombre: nombre(s), conEstado: filtro == .todas, abierta: abierta == s.id) { abierta = abierta == s.id ? nil : s.id }
                            }
                        }
                    }
                }
            } else if let modelo, let f = modelo.fallo {
                Grupo { Reintento(texto: "No se han podido leer las sesiones. \(f)") { await modelo.leer() }.modifier(EnFila()) }
            } else {
                Grupo { Text("Leyendo las sesiones…").meta().modifier(EnFila()) }
            }
        }
        .task(id: visible) {
            let m = modelo ?? Sesiones(link.pasarela)
            modelo = m
            if visible { await m.seguir() }
        }
        .modifier(BuscaNombres(nombres: nombres, ids: Set((modelo?.lista ?? []).compactMap(\.client_id))))
    }

    private func nombre(_ s: SesionGuardada) -> String {
        Textos.nombreSesion(s, aparatos: nombres?.aparatos, borrados: nombres?.borrados ?? [], vivas: conv.link.casa?.sessions)
    }

    private func filtros(_ m: Sesiones, _ filtro: FiltroSesiones) -> some View {
        HStack(spacing: 6) {
            ForEach(FiltroSesiones.allCases) { f in
                Button { elegido = f } label: {
                    HStack(spacing: 6) {
                        Text(f.nombre)
                        Text("\(m.cuantas(f))").monospacedDigit().opacity(0.75)
                    }
                    .font(Tipo.texto(13, peso: 550)).foregroundStyle(f == filtro ? Color.sobreAccion : .hueso)
                    .padding(.horizontal, 12).frame(height: 30)
                    .background(Capsule().fill(f == filtro ? Color.accion : .velo))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(f == .revoked ? "Clave o agente retirado" : f.nombre)
                .accessibilityLabel("\(f == .revoked ? "Clave o agente retirado" : f.nombre), \(m.cuantas(f))")
                .accessibilityAddTraits(f == filtro ? .isSelected : [])
            }
        }
        .fixedSize()
    }
}

/// Looks for the devices of `ids` as they show up.
struct BuscaNombres: ViewModifier {
    let nombres: NombresAparatos?
    let ids: Set<String>
    @Environment(AgentLink.self) private var link

    private struct Clave: Equatable {
        let ids: Set<String>
        let puede: Bool
        let de: ObjectIdentifier?
    }

    func body(content: Content) -> some View {
        content.onChange(of: Clave(ids: ids, puede: link.puede("devices"), de: nombres.map(ObjectIdentifier.init)), initial: true) { _, k in
            // On its own: more ids must not cut the read that is on its way.
            if k.puede, let nombres { Task { await nombres.buscar(k.ids) } }
        }
    }
}

private struct ColumnasGuardada<A: View, B: View, C: View, D: View>: View {
    @ViewBuilder let aparato: A
    @ViewBuilder let empezo: B
    @ViewBuilder let turnos: C
    @ViewBuilder let ultimo: D

    var body: some View {
        let _ = cuerpo("ColumnasGuardada")
        HStack(spacing: 10) {
            aparato.frame(maxWidth: .infinity, alignment: .leading)
            empezo.frame(width: 104, alignment: .leading)
            turnos.frame(width: 46, alignment: .trailing)
            ultimo.frame(width: 78, alignment: .trailing)
            Color.clear.frame(width: 12, height: 1)
        }
        .lineLimit(1)
    }
}

private struct FilaGuardada: View {
    let sesion: SesionGuardada
    let nombre: String
    let conEstado: Bool
    let abierta: Bool
    let abrir: () -> Void
    @State private var hover = false

    var body: some View {
        let _ = cuerpo("FilaGuardada")
        let modos = Textos.modos(entra: sesion.input_mode, sale: sesion.output_mode)
        let empezo = Textos.empezo(sesion.started_at)
        let bajo = [conEstado ? Textos.estadoSesion(sesion.status) : nil, modos].compactMap { $0 }.joined(separator: " · ")
        VStack(alignment: .leading, spacing: 0) {
            Button(action: abrir) {
                ColumnasGuardada {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(verbatim: nombre).font(Tipo.texto(15, peso: 550)).foregroundStyle(Color.hueso).truncationMode(.middle)
                            if sesion.status == "error" { EstadoIcono(tono: .bad, tam: 11) }
                        }
                        if !bajo.isEmpty { Text(bajo).meta() }
                    }
                } empezo: { Text(empezo).foregroundStyle(Color.huesoSuave) } turnos: {
                    Text(sesion.turn_count.map { "\($0)" } ?? "—")
                } ultimo: { Text(Textos.medido(sesion.last_latencies?.turn_e2e_ms)) }
                    .font(Tipo.texto(14)).monospacedDigit().foregroundStyle(Color.hueso)
                    .overlay(alignment: .trailing) { FlechaFila(abierta: abierta) }
                    .padding(.horizontal, 16).padding(.vertical, 9).frame(minHeight: 50)
                    .background(hover ? Color.velo : .clear)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hover = $0 }
            .help(nombre)
            .accessibilityLabel([nombre, Textos.estadoSesion(sesion.status), modos?.replacingOccurrences(of: "→", with: "a"), "empezó el \(empezo)",
                                 sesion.turn_count.map { $0 == 1 ? "1 turno" : "\($0) turnos" }].compactMap { $0 }.joined(separator: ", "))
            .accessibilityValue(abierta ? "Desplegado" : "Plegado")
            if abierta { TurnosSesion(id: sesion.id, viva: sesion.status == "active", tiempos: sesion.last_latencies).padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 16) }
        }
    }
}

struct FlechaFila: View {
    let abierta: Bool
    var body: some View {
        let _ = cuerpo("FlechaFila")
        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(Color.huesoSuave).rotationEffect(.degrees(abierta ? 90 : 0))
    }
}

/// A session's turns, one at a time, each with its stages. Until they come, or if they do not, the
/// three times the list already has.
struct TurnosSesion: View {
    let id: String
    /// Still open: more is to come.
    let viva: Bool
    let tiempos: EstadoSistema.Sesion.Tiempos?
    @Environment(AgentLink.self) private var link
    @Environment(\.ventanaVisible) private var visible
    @State private var lectura: LecturaSesion?
    /// The turn being looked at; `nil`, the last one, whichever it is.
    @State private var turno: Int?

    private struct Clave: Equatable { let viva, visible: Bool }

    var body: some View {
        let _ = cuerpo("TurnosSesion")
        let detalle = lectura?.detalle
        VStack(alignment: .leading, spacing: 12) {
            if let detalle, let i = detalle.turnos.firstIndex(where: { $0.id == turno }) ?? detalle.turnos.indices.last {
                EtapasTurno(turno: detalle.turnos[i], numero: i + 1, de: detalle.turnos.count, media: Textos.mediaSesion(detalle.summary)) { paso in
                    let j = i + paso
                    guard detalle.turnos.indices.contains(j) else { return }
                    turno = j == detalle.turnos.indices.last ? nil : detalle.turnos[j].id
                }
            } else if detalle != nil {
                Text("Esta sesión aún no tiene turnos.").meta()
            } else {
                TiemposTurno(tiempos: tiempos)
                if let f = lectura?.fallo { Text(f).meta() }
            }
        }
        .task(id: Clave(viva: viva, visible: visible)) {
            let l = lectura ?? LecturaSesion(link.pasarela, id: id)
            lectura = l
            if visible { await l.seguir(viva: viva) }
        }
    }
}

struct EtapasTurno: View {
    let turno: TurnoSesion
    let numero, de: Int
    let media: String?
    let mover: (Int) -> Void

    var body: some View {
        let _ = cuerpo("EtapasTurno")
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text("Turno \(numero) de \(de)").font(Tipo.texto(13, peso: 600)).monospacedDigit().foregroundStyle(Color.hueso)
                Spacer(minLength: 8)
                paso("Turno anterior", "chevron.left", -1).disabled(numero <= 1)
                paso("Turno siguiente", "chevron.right", 1).disabled(numero >= de)
            }
            ForEach(Array(turno.etapas.enumerated()), id: \.offset) { _, e in
                HStack(spacing: 12) {
                    Text(Textos.etapa(e.stage)).font(Tipo.texto(14, peso: e.clave ? 600 : 400)).foregroundStyle(e.clave ? Color.hueso : .huesoSuave).frame(width: 156, alignment: .leading)
                    GeometryReader { g in
                        let total = max(turno.total, 1)
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.veta)
                            Capsule().fill(e.clave ? Color.hueso : .huesoSuave)
                                .frame(width: max(4, g.size.width * (e.hasta - e.desde) / total))
                                .offset(x: min(g.size.width - 4, g.size.width * e.desde / total))
                        }
                    }
                    .frame(height: 8).accessibilityHidden(true)
                    Text(Textos.medido(e.hasta)).font(Tipo.texto(14, peso: e.clave ? 600 : 400)).monospacedDigit().foregroundStyle(e.clave ? Color.hueso : .huesoSuave).frame(width: 60, alignment: .trailing)
                }
                .accessibilityElement(children: .combine)
            }
            Text("Cada barra va desde que acaba el paso anterior; la cifra es el tiempo desde el principio del turno." + (media.map { "\n\($0)" } ?? "")).meta()
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func paso(_ nombre: String, _ icono: String, _ n: Int) -> some View {
        Button { mover(n) } label: { Label(nombre, systemImage: icono) }.buttonStyle(BotonIcono()).help(nombre)
    }
}
