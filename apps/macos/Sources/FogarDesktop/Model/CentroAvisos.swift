import FogarWire
import Foundation
import UserNotifications

/// What the person does with an alert kept in Notification Center.
enum RespuestaAviso: String { case abrir, hecho, posponer, continuar }

/// Where an alert waits once it is out of the way.
protocol CentroAvisos: AnyObject {
    var alResponder: (String, RespuestaAviso) -> Void { get set }
    /// `fallo`: why what the person asked from there could not be done.
    func poner(_ a: WireAlert, fallo: String?)
    func quitar(_ id: String)
    /// Only these are still unseen: any other goes.
    func conservar(_ ids: Set<String>)
}

/// macOS's own Notification Center. Always `passive`: straight to the list, with no banner or sound,
/// as the floating card has already said it (tried on macOS 26, 2026-12-29).
final class CentroSistema: NSObject, CentroAvisos, UNUserNotificationCenterDelegate {
    var alResponder: (String, RespuestaAviso) -> Void = { _, _ in }
    private let centro = UNUserNotificationCenter.current()
    private var vivos: Set<String>?
    /// Asked to be kept and not taken back since: macOS may answer late.
    private var guardados: Set<String> = []

    /// Before the app ends launching, or the click that opened it is lost. `nil` outside an app
    /// bundle, where macOS has no center to give.
    static func delSistema() -> CentroSistema? { Bundle.main.bundleIdentifier == nil ? nil : CentroSistema() }

    private override init() {
        super.init()
        centro.delegate = self
        func boton(_ r: RespuestaAviso, _ titulo: String, _ o: UNNotificationActionOptions = [], icono: String? = nil) -> UNNotificationAction {
            UNNotificationAction(identifier: r.rawValue, title: titulo, options: o,
                                 icon: icono.map { UNNotificationActionIcon(systemImageName: $0) })
        }
        func clase(_ id: String, _ b: [UNNotificationAction]) -> UNNotificationCategory {
            UNNotificationCategory(identifier: id, actions: b, intentIdentifiers: [])
        }
        centro.setNotificationCategories([
            clase("Hecho", [boton(.hecho, "Hecho", icono: "checkmark"), boton(.posponer, Textos.posponer, icono: "clock")]),
            clase("Visto", [boton(.hecho, "Visto", icono: "checkmark"), boton(.posponer, Textos.posponer, icono: "clock")]),
            clase("espera", [boton(.continuar, Textos.continuar, .foreground), boton(.hecho, Textos.noContinuar)]),
        ])
    }

    func poner(_ a: WireAlert, fallo: String?) {
        let c = UNMutableNotificationContent()
        c.title = Textos.texto(a)
        c.subtitle = Textos.detalle(a, ahora: Date())
        c.body = fallo ?? Textos.estado(a) ?? ""
        c.categoryIdentifier = a.outcome == .waiting ? "espera" : Textos.visto(a)
        c.interruptionLevel = .passive
        let id = a.id
        guardados.insert(id)
        Task {
            // Asked the first time there is something to keep; answered no, it waits in the app's list.
            guard (try? await centro.requestAuthorization(options: [.alert])) == true,
                  guardados.contains(id) else { return } // Seen while the question was up.
            try? await centro.add(UNNotificationRequest(identifier: id, content: c, trigger: nil))
            if !guardados.contains(id) { quitar(id) }
        }
    }

    func quitar(_ id: String) {
        guardados.remove(id)
        centro.removeDeliveredNotifications(withIdentifiers: [id])
    }

    func conservar(_ ids: Set<String>) {
        guard ids != vivos else { return }
        vivos = ids
        guardados.formIntersection(ids)
        // Also those of another run of the app. Not on the main thread: hence `@Sendable`.
        centro.getDeliveredNotifications { @Sendable entregadas in
            let sobran = entregadas.map(\.request.identifier).filter { !ids.contains($0) }
            if !sobran.isEmpty { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: sobran) }
        }
    }

    /// With the app in front macOS asks, and without this answer it would keep none.
    nonisolated func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                            withCompletionHandler listo: @escaping (UNNotificationPresentationOptions) -> Void) {
        listo([.list])
    }

    nonisolated func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse,
                                            withCompletionHandler listo: @escaping () -> Void) {
        let id = r.notification.request.identifier
        let que = RespuestaAviso(rawValue: r.actionIdentifier) ?? .abrir // A click on it.
        Task { @MainActor in alResponder(id, que) }
        listo()
    }
}
