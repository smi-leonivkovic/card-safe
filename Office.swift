import Foundation
import UserNotifications

/// True when this Mac sits in the same local network as the NAS. A VPN doesn't count: from home a big backup takes days.
enum Office {
    static func here(_ host: String) -> Bool {
        if let test = ProcessInfo.processInfo.environment["CARDSAFE_OFFICE"] { return test == "1" }
        guard let nas = address(host) else { return false }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return false }
        defer { freeifaddrs(list) }
        return sequence(first: list, next: { $0?.pointee.ifa_next }).contains { entry in
            guard let item = entry?.pointee, String(cString: item.ifa_name).hasPrefix("en"),
                  let own = ipv4(item.ifa_addr), let mask = ipv4(item.ifa_netmask), mask != 0 else { return false }
            return own & mask == nas & mask
        }
    }

    private static func ipv4(_ address: UnsafeMutablePointer<sockaddr>?) -> UInt32? {
        guard let address, address.pointee.sa_family == UInt8(AF_INET) else { return nil }
        return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
    }

    private static func address(_ host: String) -> UInt32? {
        var hints = addrinfo(), result: UnsafeMutablePointer<addrinfo>?
        hints.ai_family = AF_INET
        guard getaddrinfo(host, nil, &hints, &result) == 0 else { return nil }
        defer { freeaddrinfo(result) }
        return ipv4(result?.pointee.ai_addr)
    }
}

/// Dated folders (20261223_Pacha) on a drive, up to three levels deep, newest first.
enum Shoots {
    static func on(_ drive: URL) -> [URL] {
        func look(_ folder: URL, _ depth: Int) -> [URL] {
            let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? []
            return items.flatMap { item -> [URL] in
                guard (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return [] }
                if item.lastPathComponent.range(of: "^20[0-9]{6}_", options: .regularExpression) != nil { return [item] }
                return depth < 3 ? look(item, depth + 1) : []
            }
        }
        return look(drive, 1).sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
}

/// The message that offers a backup. Clicking "Back up" starts it, clicking the message opens the panel.
final class Notices: NSObject, UNUserNotificationCenterDelegate {
    var backUp: () -> Void = {}
    var open: () -> Void = {}
    private let center = UNUserNotificationCenter.current()

    func start() {
        center.delegate = self
        let yes = UNNotificationAction(identifier: "yes", title: "Back up")
        let no = UNNotificationAction(identifier: "no", title: "Not now")
        center.setNotificationCategories([UNNotificationCategory(identifier: "offer", actions: [yes, no], intentIdentifiers: [])])
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func show(_ title: String, _ text: String, offer: Bool) {
        let content = UNMutableNotificationContent()
        content.title = title; content.body = text; content.sound = .default
        if offer { content.categoryIdentifier = "offer" }
        center.add(UNNotificationRequest(identifier: "backup", content: content, trigger: nil))
    }

    func clear() { center.removeDeliveredNotifications(withIdentifiers: ["backup"]) }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .list, .sound] }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let action = response.actionIdentifier
        await MainActor.run {
            if action == "yes" { backUp() } else if action == UNNotificationDefaultActionIdentifier { open() }
        }
    }
}
