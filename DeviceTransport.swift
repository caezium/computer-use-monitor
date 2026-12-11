import CryptoKit
import Darwin
import Foundation
import Network
import Security

enum DeviceTransportError: LocalizedError {
    case noRoute, invalidMessage, timeout, identity

    var errorDescription: String? {
        switch self {
        case .noRoute: return "Connect to the same LAN or Tailscale network and check the other Mac again."
        case .invalidMessage: return "The other Mac did not accept the request."
        case .timeout: return "The other Mac did not respond."
        case .identity: return "Couldn’t load or create this Mac’s secure pairing identity."
        }
    }
}

struct DeviceInterface: Hashable {
    let name: String
    let address: IPv4Address
    let mask: UInt32
    let kind: Kind

    enum Kind {
        case lan, tailscale, loopback

        var label: String { self == .tailscale ? "Tailscale" : "LAN" }
    }

    func reaches(_ peer: IPv4Address) -> Bool {
        let target = Self.number(peer)
        switch kind {
        case .lan:
            return Self.isLAN(target) && target & mask == Self.number(address) & mask
        case .tailscale:
            return Self.isTailnet(target)
        case .loopback:
            return peer == address
        }
    }

    static func current() -> [DeviceInterface] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        return sequence(first: first, next: { $0.pointee.ifa_next }).compactMap { pointer in
            let entry = pointer.pointee
            guard let address = entry.ifa_addr, let mask = entry.ifa_netmask,
                  address.pointee.sa_family == AF_INET, mask.pointee.sa_family == AF_INET,
                  entry.ifa_flags & UInt32(IFF_UP) != 0 else { return nil }
            let name = String(cString: entry.ifa_name)
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let netmask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let kind: Kind
            if name.hasPrefix("utun"), isTailnet(UInt32(bigEndian: ip)) {
                kind = .tailscale
            } else if ["en", "bridge", "bond"].contains(where: { name.hasPrefix($0) }),
                      isLAN(UInt32(bigEndian: ip)), netmask != 0 {
                kind = .lan
            } else {
                return nil
            }
            guard let ipv4 = withUnsafeBytes(of: ip, { IPv4Address(Data($0)) }) else { return nil }
            return DeviceInterface(name: name, address: ipv4, mask: UInt32(bigEndian: netmask), kind: kind)
        }
    }

    private static func number(_ address: IPv4Address) -> UInt32 {
        address.rawValue.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func isLAN(_ address: UInt32) -> Bool {
        address >> 24 == 10 || address >> 20 == 0xac1
            || address >> 16 == 0xc0a8 || address >> 16 == 0xa9fe
    }

    private static func isTailnet(_ address: UInt32) -> Bool {
        address >> 22 == 0x191
    }
}

final class DeviceNetwork {
    private var tailnetAddresses = Set<IPv4Address>()
    private var lastCandidates = Set<IPv4Address>()
    private var lastCheck = Date.distantPast
    private var checking = false

    func interfaces() -> [DeviceInterface] {
        let available = DeviceInterface.current()
        let candidates = Set(available.filter { $0.kind == .tailscale }.map(\.address))
        if candidates != lastCandidates {
            lastCandidates = candidates
            tailnetAddresses.formIntersection(candidates)
            lastCheck = .distantPast
        }
        if !candidates.isEmpty, !checking, Date().timeIntervalSince(lastCheck) > 30 {
            checking = true
            lastCheck = Date()
            DispatchQueue.global(qos: .utility).async {
                let addresses = Self.tailscaleAddresses()
                DispatchQueue.main.async {
                    self.tailnetAddresses = addresses.intersection(self.lastCandidates)
                    self.checking = false
                }
            }
        }
        return available.filter { $0.kind != .tailscale || tailnetAddresses.contains($0.address) }
    }

    private static func tailscaleAddresses() -> Set<IPv4Address> {
        let commands = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale",
                        "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
        for command in commands where FileManager.default.isExecutableFile(atPath: command) {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: command)
            process.arguments = ["ip", "-4"]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do { try process.run() }
            catch { continue }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                if process.isRunning { process.terminate() }
            }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { continue }
            let addresses = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isWhitespace).compactMap { IPv4Address(String($0)) }
            if !addresses.isEmpty { return Set(addresses) }
        }
        return []
    }
}

struct DeviceIdentity {
    let identity: sec_identity_t
    let fingerprint: Data

    init(directory: URL) throws {
        let url = directory.appendingPathComponent("identity")
        if !FileManager.default.fileExists(atPath: url.path) {
            try Self.generate(in: directory, destination: url)
        }
        let certificateData = try Data(contentsOf: url.appendingPathComponent("certificate.der"))
        let privateKeyData = try Data(contentsOf: url.appendingPathComponent("private-key.der"))
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        guard let certificate = SecCertificateCreateWithData(nil, certificateData as CFData),
              let key = SecKeyCreateWithData(privateKeyData as CFData, attributes as CFDictionary, nil),
              let secured = SecIdentityCreate(nil, certificate, key),
              let identity = sec_identity_create(secured) else { throw DeviceTransportError.identity }
        self.identity = identity
        fingerprint = Data(SHA256.hash(data: certificateData))
    }

    private static func generate(in directory: URL, destination: URL) throws {
        let temporary = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: temporary) }
        try openssl(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "3650",
                     "-subj", "/CN=Computer Use Monitor", "-keyout", "private.pem",
                     "-outform", "DER", "-out", "certificate.der"], in: temporary)
        try openssl(["rsa", "-in", "private.pem", "-outform", "DER", "-out", "private-key.der"], in: temporary)
        try FileManager.default.removeItem(at: temporary.appendingPathComponent("private.pem"))
        try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                              ofItemAtPath: temporary.appendingPathComponent("private-key.der").path)
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    private static func openssl(_ arguments: [String], in directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.currentDirectoryURL = directory
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw DeviceTransportError.identity }
    }

    static func server(_ identity: DeviceIdentity, interface: DeviceInterface, port: NWEndpoint.Port) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity.identity)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(interface.address), port: port)
        return parameters
    }

    static func client(fingerprint: Data, interface: DeviceInterface) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
            let presented = chain?.first.map { Data(SHA256.hash(data: SecCertificateCopyData($0) as Data)) }
            complete(presented == fingerprint)
        }, .main)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(interface.address), port: .any)
        return parameters
    }
}

final class DeviceExchange {
    enum Mode {
        case server((Data) throws -> Data)
        case client(Data)
    }

    private static let maximumRequestSize = 16 * 1024
    private static let maximumReplySize = 16 * 1024 * 1024
    private let connection: NWConnection
    private let mode: Mode
    private let interface: DeviceInterface
    private var completion: ((Result<Data, Error>) -> Void)?

    init(_ connection: NWConnection, interface: DeviceInterface, mode: Mode,
         completion: @escaping (Result<Data, Error>) -> Void) {
        self.connection = connection
        self.interface = interface
        self.mode = mode
        self.completion = completion
    }

    func start() {
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                guard case .hostPort(.ipv4(let address), _) = self.connection.currentPath?.localEndpoint,
                      address.rawValue == self.interface.address.rawValue else {
                    self.finish(.failure(DeviceTransportError.noRoute))
                    return
                }
                self.exchange()
            case .failed(let error), .waiting(let error): self.finish(.failure(error))
            case .cancelled: self.finish(.failure(DeviceTransportError.noRoute))
            default: break
            }
        }
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            self?.finish(.failure(DeviceTransportError.timeout))
        }
    }

    func cancel() { finish(.failure(DeviceTransportError.noRoute)) }

    private func exchange() {
        switch mode {
        case .client(let request):
            send(request, limit: Self.maximumRequestSize) {
                self.receive(limit: Self.maximumReplySize) { self.finish(.success($0)) }
            }
        case .server(let handle):
            receive(limit: Self.maximumRequestSize) { data in
                do { self.send(try handle(data), limit: Self.maximumReplySize) { self.finish(.success(Data())) } }
                catch { self.finish(.failure(error)) }
            }
        }
    }

    private func receive(limit: Int, _ handle: @escaping (Data) -> Void) {
        read(count: 4) { header in
            let count = header.reduce(0) { ($0 << 8) | Int($1) }
            guard count > 0, count <= limit else {
                self.finish(.failure(DeviceTransportError.invalidMessage))
                return
            }
            self.read(count: count, handle)
        }
    }

    private func read(count: Int, _ handle: @escaping (Data) -> Void) {
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
            guard self.completion != nil else { return }
            guard let data, data.count == count, error == nil else {
                self.finish(.failure(error ?? DeviceTransportError.invalidMessage))
                return
            }
            handle(data)
        }
    }

    private func send(_ data: Data, limit: Int, complete: @escaping () -> Void) {
        guard data.count > 0, data.count <= limit else {
            finish(.failure(DeviceTransportError.invalidMessage))
            return
        }
        var length = UInt32(data.count).bigEndian
        let header = withUnsafeBytes(of: &length) { Data($0) }
        connection.send(content: header + data, completion: .contentProcessed { error in
            guard self.completion != nil else { return }
            if let error { self.finish(.failure(error)) }
            else { complete() }
        })
    }

    private func finish(_ result: Result<Data, Error>) {
        guard let completion else { return }
        self.completion = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        completion(result)
    }
}
