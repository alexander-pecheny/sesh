import Foundation

/// An iPhone or iPad the Mac can see, once however many ways it is connected.
struct Phone: Identifiable, Hashable {
    var udid: String
    var name: String
    /// "iPhone" or "iPad".
    var kind: String
    /// Whether the Mac reaches it only over Wi-Fi.
    var wifi: Bool
    var id: String { udid }
}

/// The phones usbmuxd sees, kept current as they come and go.
@MainActor
final class Phones: ObservableObject {
    static let shared = Phones()

    @Published private(set) var all: [Phone] = []
    private var attached: [Int: Usbmux.Device] = [:]
    private var names: [String: (name: String, kind: String)] = [:]
    private var opened: [String: PhoneFiles] = [:]

    private init() {
        Thread.detachNewThread {
            while true {
                try? Usbmux.listen { event in DispatchQueue.main.async { Phones.shared.handle(event) } }
                DispatchQueue.main.async { Phones.shared.attached = [:] }
                Thread.sleep(forTimeInterval: 2)
            }
        }
    }

    func files(_ udid: String) -> PhoneFiles {
        if let files = opened[udid] { return files }
        let files = PhoneFiles(udid: udid, name: name(of: udid))
        opened[udid] = files
        return files
    }

    private func handle(_ event: Usbmux.Event) {
        switch event {
        case .attached(let device):
            attached[device.id] = device
            if names[device.udid] == nil { name(device.udid) }
        case .detached(let id):
            attached[id] = nil
        }
        publish()
    }

    /// A phone's name, remembered from the last time the Mac saw it, so a Side can name one that is away.
    func name(of udid: String) -> String {
        names[udid]?.name ?? (UserDefaults.standard.dictionary(forKey: "phoneNames")?[udid] as? String) ?? "The phone"
    }

    func connected(_ udid: String) -> Bool { all.contains { $0.udid == udid } }

    private func name(_ udid: String) {
        DispatchQueue.global().async {
            let lockdown = try? Lockdown(udid)
            let name = (try? lockdown?.value("DeviceName")) as? String
            let kind = (try? lockdown?.value("DeviceClass")) as? String
            DispatchQueue.main.async {
                Phones.shared.names[udid] = (name ?? "iPhone", kind == "iPad" ? "iPad" : "iPhone")
                if let name {
                    var known = UserDefaults.standard.dictionary(forKey: "phoneNames") ?? [:]
                    known[udid] = name
                    UserDefaults.standard.set(known, forKey: "phoneNames")
                }
                Phones.shared.opened[udid]?.name = name ?? "The phone"
                Phones.shared.publish()
            }
        }
    }

    private func publish() {
        all = Dictionary(grouping: attached.values, by: \.udid).compactMap { udid, devices in
            names[udid].map { Phone(udid: udid, name: $0.name, kind: $0.kind, wifi: devices.allSatisfy(\.wifi)) }
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
