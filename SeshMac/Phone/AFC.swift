import Foundation

/// Apple File Conduit: the phone's file service, rooted at Media or at an app's container.
final class AFC {
    struct Info {
        var folder: Bool
        var link: String?
        var size: Int64
        var modified: Date
    }

    enum Mode: UInt64 {
        case read = 1
        case write = 3
    }

    /// How much a read or write moves at a time.
    static let chunk = 1 << 20

    private let wire: Wire
    private var packet: UInt64 = 0

    init(_ wire: Wire) { self.wire = wire }

    func list(_ path: String) throws -> [String] {
        try strings(call(3, name(path))).filter { $0 != "." && $0 != ".." }
    }

    func info(_ path: String) throws -> Info {
        let fields = try strings(call(10, name(path)))
        var values: [String: String] = [:]
        for i in stride(from: 0, to: fields.count - 1, by: 2) { values[fields[i]] = fields[i + 1] }
        return Info(
            folder: values["st_ifmt"] == "S_IFDIR",
            link: values["st_ifmt"] == "S_IFLNK" ? values["LinkTarget"] : nil,
            size: Int64(values["st_size"] ?? "") ?? 0,
            modified: Date(timeIntervalSince1970: (Double(values["st_mtime"] ?? "") ?? 0) / 1e9)
        )
    }

    func open(_ path: String, _ mode: Mode) throws -> UInt64 {
        var payload = Data()
        payload.append(mode.rawValue)
        return try call(13, payload + name(path)).integer(at: 0)
    }

    func read(_ handle: UInt64, _ count: Int) throws -> Data {
        var payload = Data()
        payload.append(handle)
        payload.append(UInt64(count))
        return try call(15, payload)
    }

    func write(_ handle: UInt64, _ data: Data) throws {
        var payload = Data()
        payload.append(handle)
        _ = try call(16, payload + data, head: 8)
    }

    func close(_ handle: UInt64) throws {
        var payload = Data()
        payload.append(handle)
        _ = try call(20, payload)
    }

    func makeFolder(_ path: String) throws { _ = try call(9, name(path)) }

    func rename(_ path: String, to target: String) throws { _ = try call(24, name(path) + name(target)) }

    /// Removes a file, or a folder with everything in it.
    func remove(_ path: String) throws { _ = try call(34, name(path)) }

    /// Sends one operation and returns its reply's data; `head` is how much of `payload` is
    /// header rather than file data.
    private func call(_ operation: UInt64, _ payload: Data, head: Int? = nil) throws -> Data {
        var packet = Data("CFA6LPAA".utf8)
        packet.append(UInt64(40 + payload.count))
        packet.append(UInt64(40 + (head ?? payload.count)))
        packet.append(self.packet)
        packet.append(operation)
        self.packet += 1
        try wire.send(packet + payload)
        let header = try wire.read(40)
        let data = try wire.read(Int(header.integer(at: 8, as: UInt64.self)) - 40)
        if header.integer(at: 32, as: UInt64.self) == 1 {
            let status = data.integer(at: 0, as: UInt64.self)
            guard status == 0 else { throw PhoneError.afc(status) }
        }
        return data
    }

    private func name(_ path: String) -> Data { Data(path.utf8) + [0] }

    private func strings(_ data: Data) -> [String] {
        data.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) }
    }
}

extension Lockdown {
    func media() throws -> AFC { AFC(try start("com.apple.afc")) }

    /// An app's container with only its Documents folder open, at `/Documents`.
    func documents(_ bundle: String) throws -> AFC {
        let wire = try start("com.apple.mobile.house_arrest")
        try wire.sendPlist(["Command": "VendDocuments", "Identifier": bundle])
        if let error = try wire.receivePlist()["Error"] as? String { throw PhoneError.refused(error) }
        return AFC(wire)
    }

    /// The user's apps that share files through Finder, as installation_proxy describes them.
    func sharingApps() throws -> [[String: Any]] {
        let wire = try start("com.apple.mobile.installation_proxy")
        try wire.sendPlist(["Command": "Browse", "ClientOptions": [
            "ApplicationType": "User",
            "ReturnAttributes": ["CFBundleIdentifier", "CFBundleDisplayName", "CFBundleName", "UIFileSharingEnabled"],
        ]])
        var apps: [[String: Any]] = []
        while true {
            let reply = try wire.receivePlist()
            if let error = reply["Error"] as? String { throw PhoneError.refused(error) }
            apps += reply["CurrentList"] as? [[String: Any]] ?? []
            if reply["Status"] as? String == "Complete" || reply.isEmpty { break }
        }
        return apps.filter { $0["UIFileSharingEnabled"] as? Bool == true }
    }
}
