import Foundation
import Security

/// lockdownd, the phone's gatekeeper: it names the phone and, once the pairing proves this Mac,
/// starts the services that reach its files.
final class Lockdown {
    private let wire: Wire
    private let device: Usbmux.Device
    private var identity: SecIdentity?

    init(_ udid: String) throws {
        device = try Usbmux.device(udid)
        wire = try Usbmux.connect(device, port: 62078)
        _ = try request("QueryType")
    }

    func value(_ key: String) throws -> Any? {
        try request("GetValue", ["Key": key])["Value"]
    }

    /// Proves this Mac with its pair record and turns on TLS when the phone asks for it.
    func startSession() throws {
        let record = try Usbmux.pairRecord(device.udid)
        guard let host = record["HostID"] as? String, let buid = record["SystemBUID"] as? String else {
            throw PhoneError.untrusted
        }
        let identity = try Lockdown.identity(record)
        self.identity = identity
        let reply = try request("StartSession", ["HostID": host, "SystemBUID": buid])
        if reply["EnableSessionSSL"] as? Bool == true { try wire.secure(identity) }
    }

    /// Starts `service` and opens a stream to it; needs a session.
    func start(_ service: String) throws -> Wire {
        let reply = try request("StartService", ["Service": service])
        guard let port = reply["Port"] as? Int else { throw PhoneError.refused(service) }
        let stream = try Usbmux.connect(device, port: UInt16(port))
        if reply["EnableServiceSSL"] as? Bool == true, let identity { try stream.secure(identity) }
        return stream
    }

    private func request(_ name: String, _ options: [String: Any] = [:]) throws -> [String: Any] {
        try wire.sendPlist(options.merging(["Label": "Sesh", "Request": name]) { $1 })
        let reply = try wire.receivePlist()
        switch reply["Error"] as? String {
        case nil: return reply
        case "InvalidHostID", "SessionInactive": throw PhoneError.untrusted
        case "PasswordProtected": throw PhoneError.locked
        case let error?: throw PhoneError.refused(error)
        }
    }

    private static func identity(_ record: [String: Any]) throws -> SecIdentity {
        guard let certificate = (record["HostCertificate"] as? Data).flatMap(der).flatMap({ SecCertificateCreateWithData(nil, $0 as CFData) }),
              let pem = record["HostPrivateKey"] as? Data, let keyData = der(pem),
              let key = SecKeyCreateWithData(rsaKey(keyData) as CFData, [
                  kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate,
              ] as CFDictionary, nil),
              let identity = SecIdentityCreate(nil, certificate, key)
        else { throw PhoneError.untrusted }
        return identity
    }

    private static func der(_ pem: Data) -> Data? {
        let body = String(decoding: pem, as: UTF8.self).split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
        return Data(base64Encoded: body)
    }

    /// The PKCS#1 key inside a PKCS#8 one, which is the last element of its outer sequence;
    /// a PKCS#1 key comes back as it is.
    private static func rsaKey(_ der: Data) -> Data {
        var items: [(tag: UInt8, body: Data)] = []
        var at = der.startIndex
        let (_, outer) = element(der, &at)
        at = outer.startIndex
        while at < outer.endIndex { items.append(element(outer, &at)) }
        guard items.count == 3, items[1].tag == 0x30, items[2].tag == 0x04 else { return der }
        return items[2].body
    }

    private static func element(_ data: Data, _ at: inout Data.Index) -> (UInt8, Data) {
        let tag = data[at]
        var length = Int(data[at + 1])
        at += 2
        if length & 0x80 != 0 {
            let count = length & 0x7f
            length = data[at ..< at + count].reduce(0) { $0 << 8 | Int($1) }
            at += count
        }
        defer { at += length }
        return (tag, data[at ..< at + length])
    }
}

extension Wire {
    func sendPlist(_ message: [String: Any]) throws {
        let plist = try PropertyListSerialization.data(fromPropertyList: message, format: .xml, options: 0)
        var packet = Data()
        packet.append(UInt32(plist.count).byteSwapped)
        packet.append(plist)
        try send(packet)
    }

    func receivePlist() throws -> [String: Any] {
        let size = try read(4).integer(at: 0, as: UInt32.self).byteSwapped
        let plist = try read(Int(size))
        return try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any] ?? [:]
    }
}
