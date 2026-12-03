import Foundation

/// The Mac's usbmuxd, which finds phones on USB and Wi-Fi and opens connections to their ports.
enum Usbmux {
    struct Device: Hashable {
        var id: Int
        var udid: String
        var wifi: Bool
    }

    enum Event {
        case attached(Device)
        case detached(Int)
    }

    static func devices() throws -> [Device] {
        let reply = try request(["MessageType": "ListDevices"])
        return (reply["DeviceList"] as? [[String: Any]] ?? []).compactMap(device)
    }

    /// The phone's connection over USB if it has one, else over Wi-Fi.
    static func device(_ udid: String) throws -> Device {
        guard let device = try devices().filter({ $0.udid == udid }).min(by: { !$0.wifi && $1.wifi }) else {
            throw PhoneError.gone
        }
        return device
    }

    /// Opens a stream to `port` on the phone.
    static func connect(_ device: Device, port: UInt16) throws -> Wire {
        let wire = try Wire.usbmuxd()
        let reply = try exchange(wire, ["MessageType": "Connect", "DeviceID": device.id, "PortNumber": Int(port.byteSwapped)])
        guard reply["Number"] as? Int == 0 else { throw PhoneError.gone }
        return wire
    }

    /// The record this Mac keeps from when the user tapped Trust on the phone.
    static func pairRecord(_ udid: String) throws -> [String: Any] {
        let reply = try request(["MessageType": "ReadPairRecord", "PairRecordID": udid])
        guard let data = reply["PairRecordData"] as? Data,
              let record = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { throw PhoneError.untrusted }
        return record
    }

    /// Calls `handle` with every phone that comes or goes, starting with those already here,
    /// until usbmuxd closes the stream.
    static func listen(_ handle: (Event) -> Void) throws {
        let wire = try Wire.usbmuxd()
        _ = try exchange(wire, ["MessageType": "Listen"])
        while true {
            let message = try receive(wire)
            switch message["MessageType"] as? String {
            case "Attached": if let device = device(message) { handle(.attached(device)) }
            case "Detached": if let id = message["DeviceID"] as? Int { handle(.detached(id)) }
            default: break
            }
        }
    }

    private static func device(_ entry: [String: Any]) -> Device? {
        guard let id = entry["DeviceID"] as? Int, let properties = entry["Properties"] as? [String: Any],
              let udid = properties["SerialNumber"] as? String else { return nil }
        return Device(id: id, udid: udid, wifi: properties["ConnectionType"] as? String == "Network")
    }

    private static func request(_ message: [String: Any]) throws -> [String: Any] {
        try exchange(Wire.usbmuxd(), message)
    }

    private static func exchange(_ wire: Wire, _ message: [String: Any]) throws -> [String: Any] {
        var body = message
        body["ProgName"] = "Sesh"
        body["ClientVersionString"] = "Sesh"
        body["kLibUSBMuxVersion"] = 3
        let plist = try PropertyListSerialization.data(fromPropertyList: body, format: .xml, options: 0)
        var packet = Data()
        packet.append(UInt32(16 + plist.count))
        packet.append(UInt32(1))
        packet.append(UInt32(8))
        packet.append(UInt32(1))
        packet.append(plist)
        try wire.send(packet)
        return try receive(wire)
    }

    private static func receive(_ wire: Wire) throws -> [String: Any] {
        let size = Int(try wire.read(16).integer(at: 0, as: UInt32.self))
        let plist = try wire.read(size - 16)
        return try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any] ?? [:]
    }
}
