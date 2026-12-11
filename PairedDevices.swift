import Foundation
import Network
import Security

struct DeviceStatus: Codable, Equatable {
    struct App: Codable, Equatable {
        let key: String
        let name: String
        let canStop: Bool
        let blocked: Bool
        let activeAction: String?
    }

    let paused: Bool
    let activeCount: Int
    let apps: [App]
}

enum DeviceCommand: Codable {
    case setPaused(Bool)
    case setApp(key: String, blocked: Bool)
}

struct PairedDevice: Codable, Identifiable {
    let id: UUID
    var name: String
    fileprivate let token: Data
    fileprivate let fingerprint: Data
    fileprivate let routes: [DeviceAddress]
}

private struct DeviceAddress: Codable, Hashable {
    let address: String
    let port: UInt16
}

private struct DeviceInvite: Codable {
    let version: Int
    let device: PairedDevice
}

private struct DeviceRequest: Codable {
    enum Operation: Codable {
        case pair(name: String)
        case status
        case control(DeviceCommand)
    }

    let pairingID: UUID
    let controllerID: UUID
    let token: Data
    let operation: Operation
}

private struct DeviceReply: Codable {
    let status: DeviceStatus?
    var error: String? = nil
}

final class PairedDevices {
    struct Controller: Codable, Identifiable {
        let id: UUID
        let name: String
        fileprivate let controllerID: UUID
        fileprivate let token: Data
    }

    struct Connection: Equatable {
        let status: DeviceStatus
        let via: String
        fileprivate let route: DeviceAddress
    }

    private struct State: Codable {
        var controllerID = UUID()
        var sharing = false
        var controllers: [Controller] = []
        var devices: [PairedDevice] = []
    }

    private struct Invite {
        let id: UUID
        let token: Data
        let expires: Date
    }

    private struct RequestError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static let port: NWEndpoint.Port = 49587
    private static let invitePrefix = "CUM1."
    let name: String
    private let directory: URL
    private let port: NWEndpoint.Port
    private let interfaces: () -> [DeviceInterface]
    private let handle: (DeviceCommand?) -> DeviceStatus?
    private var state: State
    private var identity: DeviceIdentity?
    private var invite: Invite?
    private var listeners: [DeviceInterface: NWListener] = [:]
    private var addresses: [DeviceInterface: DeviceAddress] = [:]
    private var incoming: [UUID: DeviceExchange] = [:]
    private var connections: [UUID: Connection] = [:]
    private var preferredRoutes: [UUID: DeviceAddress] = [:]
    private var requests: [UUID: UUID] = [:]
    private var controls = Set<UUID>()
    private var lastPoll = Date.distantPast
    private(set) var sharingError: String?
    var onChange: (() -> Void)?

    var devices: [PairedDevice] { state.devices }
    var controllers: [Controller] { state.controllers }
    var isSharing: Bool { state.sharing }
    var canInvite: Bool { !addresses.isEmpty }
    func connection(for id: UUID) -> Connection? { connections[id] }
    func isChecking(_ id: UUID) -> Bool { requests[id] != nil }
    func isSendingControl(_ id: UUID) -> Bool { controls.contains(id) }

    init(directory: URL = HistoryStore.directory.appendingPathComponent("Paired Devices", isDirectory: true),
         port: NWEndpoint.Port = PairedDevices.port, interfaces: (() -> [DeviceInterface])? = nil,
         name: String = Host.current().localizedName ?? ProcessInfo.processInfo.hostName,
         handle: @escaping (DeviceCommand?) -> DeviceStatus?) throws {
        self.directory = directory
        self.port = port
        self.interfaces = interfaces ?? DeviceNetwork().interfaces
        self.name = String(name.prefix(80))
        self.handle = handle
        let file = directory.appendingPathComponent("peers.json")
        if FileManager.default.fileExists(atPath: file.path) {
            state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
        } else {
            state = State()
        }
        updateListeners()
    }

    func setSharing(_ enabled: Bool) throws {
        if enabled { try loadIdentity() }
        var updated = state
        updated.sharing = enabled
        try save(updated)
        if !enabled {
            invite = nil
            for listener in listeners.values { listener.cancel() }
            listeners.removeAll()
            addresses.removeAll()
            for exchange in Array(incoming.values) { exchange.cancel() }
        }
        sharingError = nil
        updateListeners()
        onChange?()
    }

    func pairingCode() throws -> String {
        guard isSharing, let identity, canInvite else { throw DeviceTransportError.noRoute }
        let token = try makeToken()
        let id = UUID()
        let device = PairedDevice(id: id, name: name, token: token, fingerprint: identity.fingerprint,
                                  routes: addresses.values.sorted { $0.address < $1.address })
        let data = try JSONEncoder().encode(DeviceInvite(version: 1, device: device))
        invite = Invite(id: id, token: token, expires: Date().addingTimeInterval(300))
        return Self.invitePrefix + data.base64EncodedString()
    }

    func pair(code: String, completion: @escaping (Result<PairedDevice, Error>) -> Void) {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard code.hasPrefix(Self.invitePrefix), code.count <= 4096,
              let data = Data(base64Encoded: String(code.dropFirst(Self.invitePrefix.count))),
              let invite = try? JSONDecoder().decode(DeviceInvite.self, from: data), invite.version == 1,
              invite.device.token.count == 32, invite.device.fingerprint.count == 32,
              !invite.device.name.isEmpty, invite.device.name.count <= 80,
              !invite.device.routes.isEmpty, invite.device.routes.count <= 16 else {
            completion(.failure(RequestError(message: "Paste a pairing code from Computer Use Monitor on the other Mac.")))
            return
        }
        do {
            // The host uses this ID to accept a retry if its first pairing reply was lost.
            try save(state)
        } catch {
            completion(.failure(error))
            return
        }
        let device = invite.device
        request(.pair(name: name), from: device) { result in
            completion(result.flatMap { connection in
                Result {
                    var updated = self.state
                    let replaced = updated.devices.filter { $0.fingerprint == device.fingerprint }
                    updated.devices.removeAll { $0.fingerprint == device.fingerprint }
                    updated.devices.append(device)
                    try self.save(updated)
                    for previous in replaced where previous.id != device.id { self.clearConnection(previous.id) }
                    self.connections[device.id] = connection
                    self.preferredRoutes[device.id] = connection.route
                    self.onChange?()
                    return device
                }
            })
        }
    }

    func forget(_ id: UUID) throws {
        var updated = state
        updated.devices.removeAll { $0.id == id }
        try save(updated)
        clearConnection(id)
        onChange?()
    }

    func revoke(_ id: UUID) throws {
        var updated = state
        updated.controllers.removeAll { $0.id == id }
        try save(updated)
        onChange?()
    }

    func tick(menuOpen: Bool) {
        updateListeners()
        let interval: TimeInterval = menuOpen ? 3 : 10
        guard Date().timeIntervalSince(lastPoll) >= interval else { return }
        lastPoll = Date()
        for device in devices where requests[device.id] == nil {
            refresh(device)
        }
    }

    func refresh(_ device: PairedDevice, command: DeviceCommand? = nil, completion: ((Error?) -> Void)? = nil) {
        guard !controls.contains(device.id) else { return }
        if command == nil, requests[device.id] != nil { return }
        let operation = UUID()
        requests[device.id] = operation
        if command != nil { controls.insert(device.id) }
        request(command.map(DeviceRequest.Operation.control) ?? .status, from: device) { result in
            guard self.requests[device.id] == operation else { return }
            self.requests.removeValue(forKey: device.id)
            let wasControl = self.controls.remove(device.id) != nil
            let previous = self.connections[device.id]
            switch result {
            case .success(let connection):
                self.connections[device.id] = connection
                self.preferredRoutes[device.id] = connection.route
                completion?(nil)
            case .failure(let error):
                self.connections.removeValue(forKey: device.id)
                completion?(error)
            }
            if wasControl || previous != self.connections[device.id] || previous == nil { self.onChange?() }
        }
    }

    private func clearConnection(_ id: UUID) {
        connections.removeValue(forKey: id)
        preferredRoutes.removeValue(forKey: id)
        requests.removeValue(forKey: id)
        controls.remove(id)
    }

    private func updateListeners() {
        guard state.sharing else { return }
        let scope = Set(interfaces())
        for interface in Array(listeners.keys) where !scope.contains(interface) {
            listeners.removeValue(forKey: interface)?.cancel()
            addresses.removeValue(forKey: interface)
            onChange?()
        }
        guard !scope.isEmpty else { return }
        do {
            try loadIdentity()
            guard let identity else { return }
            for interface in scope where listeners[interface] == nil {
                let parameters = DeviceIdentity.server(identity, interface: interface, port: port)
                let listener = try NWListener(using: parameters)
                listener.stateUpdateHandler = { [weak self, weak listener] status in
                    guard let self, let listener, self.listeners[interface] === listener else { return }
                    switch status {
                    case .ready:
                        guard let port = listener.port else { return }
                        self.addresses[interface] = DeviceAddress(address: "\(interface.address)", port: port.rawValue)
                        self.sharingError = nil
                        self.onChange?()
                    case .failed(let error):
                        self.sharingError = error.localizedDescription
                        self.addresses.removeValue(forKey: interface)
                        self.listeners.removeValue(forKey: interface)
                        listener.cancel()
                        self.onChange?()
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    guard let self else { connection.cancel(); return }
                    self.accept(connection, interface: interface)
                }
                listeners[interface] = listener
                listener.start(queue: .main)
            }
        } catch {
            sharingError = error.localizedDescription
        }
    }

    private func accept(_ connection: NWConnection, interface: DeviceInterface) {
        guard state.sharing, interfaces().contains(interface), incoming.count < 24,
              case .hostPort(let address, _) = connection.endpoint, case .ipv4(let ip) = address,
              interface.reaches(ip) else {
            connection.cancel()
            return
        }
        let id = UUID()
        let exchange = DeviceExchange(connection, interface: interface, mode: .server { [weak self] data in
            guard let self, self.state.sharing, self.interfaces().contains(interface) else {
                throw DeviceTransportError.noRoute
            }
            return try self.receive(data)
        }) { [weak self] _ in
            self?.incoming.removeValue(forKey: id)
        }
        incoming[id] = exchange
        exchange.start()
    }

    private func receive(_ data: Data) throws -> Data {
        let request = try JSONDecoder().decode(DeviceRequest.self, from: data)
        let controller = state.controllers.first { $0.id == request.pairingID }
        let paired = controller?.controllerID == request.controllerID && controller.map { matches($0.token, request.token) } == true
        let reply: DeviceReply
        switch request.operation {
        case .pair(let name):
            if paired {
                reply = DeviceReply(status: handle(nil))
            } else if let invite, invite.id == request.pairingID, invite.expires > Date(),
                      matches(invite.token, request.token) {
                let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
                var updated = state
                updated.controllers.removeAll { $0.controllerID == request.controllerID }
                updated.controllers.append(Controller(id: invite.id, name: String(name.prefix(80)),
                                                      controllerID: request.controllerID, token: invite.token))
                try save(updated)
                self.invite = nil
                reply = DeviceReply(status: handle(nil))
                onChange?()
            } else {
                reply = DeviceReply(status: nil, error: "This pairing code has expired or was already used. Copy a new code from the other Mac.")
            }
        case .status:
            guard paired else { throw DeviceTransportError.invalidMessage }
            reply = DeviceReply(status: handle(nil))
        case .control(let command):
            guard paired else { throw DeviceTransportError.invalidMessage }
            reply = DeviceReply(status: handle(command), error: "This computer-use control is no longer available. Check the device again.")
        }
        return try JSONEncoder().encode(reply)
    }

    private func request(_ operation: DeviceRequest.Operation, from device: PairedDevice,
                         completion: @escaping (Result<Connection, Error>) -> Void) {
        let request = DeviceRequest(pairingID: device.id, controllerID: state.controllerID,
                                    token: device.token, operation: operation)
        guard let data = try? JSONEncoder().encode(request) else {
            completion(.failure(DeviceTransportError.invalidMessage))
            return
        }
        let local = interfaces()
        let routes = device.routes.flatMap { route -> [(DeviceAddress, DeviceInterface)] in
            guard let ip = IPv4Address(route.address), route.port != 0 else { return [] }
            return local.filter { $0.reaches(ip) }.map { (route, $0) }
        }.sorted { lhs, rhs in
            let preferred = preferredRoutes[device.id]
            if lhs.0 == preferred || rhs.0 == preferred { return lhs.0 == preferred && rhs.0 != preferred }
            return lhs.1.kind == .lan && rhs.1.kind == .tailscale
        }
        func attempt(_ index: Int) {
            guard index < routes.count else {
                completion(.failure(DeviceTransportError.noRoute))
                return
            }
            let (route, interface) = routes[index]
            let connection = NWConnection(host: .ipv4(IPv4Address(route.address)!),
                                          port: NWEndpoint.Port(rawValue: route.port)!,
                                          using: DeviceIdentity.client(fingerprint: device.fingerprint, interface: interface))
            let exchange = DeviceExchange(connection, interface: interface, mode: .client(data)) { result in
                guard case .success(let response) = result,
                      let reply = try? JSONDecoder().decode(DeviceReply.self, from: response) else {
                    attempt(index + 1)
                    return
                }
                guard let status = reply.status else {
                    completion(.failure(RequestError(message: reply.error ?? "The other Mac did not report its activity.")))
                    return
                }
                completion(.success(Connection(status: status, via: interface.kind.label, route: route)))
            }
            exchange.start()
        }
        attempt(0)
    }

    private func loadIdentity() throws {
        if identity == nil {
            try prepareDirectory()
            identity = try DeviceIdentity(directory: directory)
        }
    }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    private func save(_ updated: State) throws {
        try prepareDirectory()
        let url = directory.appendingPathComponent("peers.json")
        let data = try JSONEncoder().encode(updated)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        state = updated
    }

    private func makeToken() throws -> Data {
        var data = Data(count: 32)
        let status = data.withUnsafeMutableBytes { raw in
            SecRandomCopyBytes(kSecRandomDefault, raw.count, raw.baseAddress!)
        }
        guard status == errSecSuccess else { throw DeviceTransportError.identity }
        return data
    }

    private func matches(_ expected: Data, _ submitted: Data) -> Bool {
        guard submitted.count == 32, expected.count == 32 else { return false }
        return zip(expected, submitted).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

extension PairedDevices {
    static func selfTest() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("paired-devices-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let loopback = DeviceInterface(name: "lo0", address: .loopback, mask: .max, kind: .loopback)
        let interfaces = { [loopback] }
        let app = "example.app"
        var paused = false
        var blocked = false
        let host = try PairedDevices(directory: directory.appendingPathComponent("host"), port: .any, interfaces: interfaces,
                                     name: "Test Host") { command in
            switch command {
            case .setPaused(let value): paused = value
            case .setApp(let key, let value):
                guard key == app else { return nil }
                blocked = value
            case nil: break
            }
            return DeviceStatus(paused: paused, activeCount: 1, apps: [
                DeviceStatus.App(key: app, name: "Example", canStop: true, blocked: blocked, activeAction: "Reading")
            ])
        }
        let clientDirectory = directory.appendingPathComponent("client")
        let client = try PairedDevices(directory: clientDirectory, interfaces: interfaces, name: "Test Controller") { _ in nil }
        let other = try PairedDevices(directory: directory.appendingPathComponent("other"),
                                      interfaces: interfaces, name: "Other Controller") { _ in nil }
        try host.setSharing(true)
        guard spinUntil({ host.canInvite }) else { throw DeviceTransportError.timeout }
        let code = try host.pairingCode()
        let invite = try JSONDecoder().decode(DeviceInvite.self, from: Data(base64Encoded: String(code.dropFirst(invitePrefix.count)))!)

        func pair(_ client: PairedDevices, _ code: String) throws -> PairedDevice {
            var result: Result<PairedDevice, Error>?
            client.pair(code: code) { result = $0 }
            guard spinUntil({ result != nil }), let result else { throw DeviceTransportError.timeout }
            return try result.get()
        }

        func encode(_ device: PairedDevice) throws -> String {
            try invitePrefix + JSONEncoder().encode(DeviceInvite(version: 1, device: device)).base64EncodedString()
        }

        let device = invite.device
        let forged = PairedDevice(id: device.id, name: device.name, token: device.token,
                                  fingerprint: Data(repeating: 0, count: 32), routes: device.routes)
        precondition((try? pair(other, encode(forged))) == nil)
        let wrongToken = PairedDevice(id: device.id, name: device.name, token: Data(repeating: 0, count: 32),
                                      fingerprint: device.fingerprint, routes: device.routes)
        precondition((try? pair(other, encode(wrongToken))) == nil)
        let paired = try pair(client, code)
        precondition(client.connection(for: paired.id)?.status.apps.first?.activeAction == "Reading")
        precondition((try? pair(other, code)) == nil)
        precondition(host.controllers.count == 1)

        let restored = try PairedDevices(directory: clientDirectory, interfaces: interfaces) { _ in nil }
        precondition(restored.devices.first?.id == paired.id)
        func control(_ command: DeviceCommand) -> Error? {
            var done = false
            var error: Error?
            restored.refresh(paired, command: command) { error = $0; done = true }
            precondition(spinUntil { done })
            return error
        }
        precondition(control(.setPaused(true)) == nil && paused)
        precondition(control(.setPaused(true)) == nil && paused)
        precondition(control(.setApp(key: app, blocked: true)) == nil && blocked)
        precondition(restored.connection(for: paired.id)?.status.apps.first?.blocked == true)
        precondition(control(.setPaused(false)) == nil && !paused)
        precondition(control(.setApp(key: app, blocked: false)) == nil && !blocked)
        precondition(control(.setApp(key: "unknown.app", blocked: true)) != nil)

        try host.setSharing(false)
        precondition(control(.setPaused(true)) != nil && !paused)
        try host.setSharing(true)
        guard spinUntil({ host.canInvite }) else { throw DeviceTransportError.timeout }
        // Use the same endpoint when the operating system assigns a new test port.
        let newCode = try host.pairingCode()
        let newDevice = try pair(restored, newCode)
        try host.revoke(newDevice.id)
        restored.refresh(newDevice)
        precondition(spinUntil { !restored.isChecking(newDevice.id) })
        precondition(restored.connection(for: newDevice.id) == nil)
        try restored.forget(newDevice.id)
        precondition(restored.devices.isEmpty)
        try host.setSharing(false)
        precondition(!host.canInvite && host.controllers.isEmpty)
        print("PASS: encrypted pairing, certificate pins, one-time credentials, activity, remote controls, persistence, and revocation")
    }

    private static func spinUntil(_ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(8)
        while !condition(), Date() < deadline {
            _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        return condition()
    }
}
