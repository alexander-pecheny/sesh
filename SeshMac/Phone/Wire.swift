import Foundation
import Security

/// A blocking byte stream to the phone, plain at first and TLS once `secure` is called. Use one
/// from one thread at a time.
final class Wire {
    private let fd: Int32
    private var tls: SSLContext?

    /// Opens a stream to usbmuxd.
    static func usbmuxd() throws -> Wire {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw PhoneError.wire("socket failed") }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (i, byte) in "/var/run/usbmuxd".utf8.enumerated() { buffer[i] = byte }
        }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, size) }
        }
        guard connected == 0 else {
            close(fd)
            throw PhoneError.wire("usbmuxd isn't running")
        }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return Wire(fd)
    }

    private init(_ fd: Int32) { self.fd = fd }

    deinit {
        if let tls { SSLClose(tls) }
        close(fd)
    }

    func send(_ data: Data) throws {
        try data.withUnsafeBytes { buffer in
            var done = 0
            while done < buffer.count {
                let base = buffer.baseAddress! + done
                if let tls {
                    var wrote = 0
                    let status = SSLWrite(tls, base, buffer.count - done, &wrote)
                    guard status == noErr else { throw PhoneError.wire("TLS write failed (\(status))") }
                    done += wrote
                } else {
                    let wrote = Darwin.send(fd, base, buffer.count - done, 0)
                    guard wrote > 0 else { throw PhoneError.wire("the connection closed") }
                    done += wrote
                }
            }
        }
    }

    /// Reads exactly `count` bytes.
    func read(_ count: Int) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { buffer in
            var done = 0
            while done < count {
                let base = buffer.baseAddress! + done
                if let tls {
                    var got = 0
                    let status = SSLRead(tls, base, count - done, &got)
                    guard status == noErr || got > 0 else { throw PhoneError.wire("TLS read failed (\(status))") }
                    done += got
                } else {
                    let got = recv(fd, base, count - done, 0)
                    guard got > 0 else { throw PhoneError.wire("the connection closed") }
                    done += got
                }
            }
        }
        return data
    }

    /// Turns on TLS from here on, presenting `identity` and accepting the phone's certificate,
    /// which the pairing already vouches for.
    func secure(_ identity: SecIdentity) throws {
        guard let context = SSLCreateContext(nil, .clientSide, .streamType) else {
            throw PhoneError.wire("TLS setup failed")
        }
        SSLSetIOFuncs(context, wireRead, wireWrite)
        SSLSetConnection(context, UnsafeRawPointer(bitPattern: Int(fd)))
        SSLSetCertificate(context, [identity] as CFArray)
        SSLSetSessionOption(context, .breakOnServerAuth, true)
        var status: OSStatus
        repeat { status = SSLHandshake(context) } while status == errSSLPeerAuthCompleted || status == errSSLWouldBlock
        guard status == noErr else { throw PhoneError.untrusted }
        tls = context
    }
}

private func wireRead(_ connection: SSLConnectionRef, _ data: UnsafeMutableRawPointer, _ length: UnsafeMutablePointer<Int>) -> OSStatus {
    let fd = Int32(Int(bitPattern: connection))
    var done = 0
    while done < length.pointee {
        let got = recv(fd, data + done, length.pointee - done, 0)
        if got <= 0 {
            length.pointee = done
            return got == 0 ? errSSLClosedGraceful : errSSLClosedAbort
        }
        done += got
    }
    return noErr
}

private func wireWrite(_ connection: SSLConnectionRef, _ data: UnsafeRawPointer, _ length: UnsafeMutablePointer<Int>) -> OSStatus {
    let fd = Int32(Int(bitPattern: connection))
    var done = 0
    while done < length.pointee {
        let wrote = send(fd, data + done, length.pointee - done, 0)
        if wrote <= 0 {
            length.pointee = done
            return errSSLClosedAbort
        }
        done += wrote
    }
    return noErr
}

extension Data {
    mutating func append<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    func integer<T: FixedWidthInteger>(at offset: Int, as: T.Type = T.self) -> T {
        var value: T = 0
        Swift.withUnsafeMutableBytes(of: &value) { $0.copyBytes(from: self[startIndex + offset ..< startIndex + offset + MemoryLayout<T>.size]) }
        return T(littleEndian: value)
    }
}
