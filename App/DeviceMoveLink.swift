import Foundation
import Network
import CryptoKit

/// The same-Wi-Fi path of a device move: one direct connection between the two devices, nothing in between.
///
/// The new device listens on a random port and puts its private-network address in the offer QR. The old device
/// connects to that address only (never anything on the internet) and sends its hello as one line. After both people
/// confirm the 6-digit code, the new device sends "ready" and the old device sends the sealed bundle; the new device
/// answers "done" once everything is saved. Control messages are single final records:
/// "ready" is receiver→sender counter 0, "done" counter 1. The bundle is sender→receiver from counter 0.
/// Anyone else who connects, or a second connection, is refused; a bad record ends the move.
enum DeviceMoveLink {
    static let maxHello = 200

    /// This device's private-network IPv4 addresses (Wi-Fi and wired), at most four.
    static func localAddresses() -> [String] {
        var result: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let item = cursor {
            defer { cursor = item.pointee.ifa_next }
            let flags = Int32(item.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, let address = item.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: item.pointee.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("bridge") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let text = String(cString: host)
            if DeviceMove.privateIPv4(text), !result.contains(text) { result.append(text) }
        }
        return Array(result.prefix(4))
    }

    // MARK: Shared connection helpers

    final class Channel: @unchecked Sendable {
        let connection: NWConnection
        private let queue: DispatchQueue
        init(_ connection: NWConnection, queue: DispatchQueue) { self.connection = connection; self.queue = queue }
        func send(_ data: Data) async throws {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                connection.send(content: data, completion: .contentProcessed { error in
                    if let error { done.resume(throwing: error) } else { done.resume() }
                })
            }
        }
        /// Up to `max` bytes, at least one. Nil when the other side closed.
        func receive(max: Int = 65_536) async throws -> Data? {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Data?, Error>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: max) { data, _, complete, error in
                    if let data, !data.isEmpty { done.resume(returning: data) }
                    else if let error { done.resume(throwing: error) }
                    else if complete { done.resume(returning: nil) }
                    else { done.resume(returning: Data()) }
                }
            }
        }
        /// One line ending in "\n", at most `max` bytes.
        func line(max: Int) async throws -> String {
            var buffer = Data()
            while true {
                guard let chunk = try await receive(max: max + 1 - buffer.count) else { throw AppFailure("The other device disconnected.") }
                buffer += chunk
                if let end = buffer.firstIndex(of: 10) {
                    guard end == buffer.count - 1, let text = String(data: buffer.prefix(end), encoding: .ascii) else { throw AppFailure("The other device sent something unexpected.") }
                    return text
                }
                guard buffer.count <= max else { throw AppFailure("The other device sent something unexpected.") }
            }
        }
        /// Reads exactly one final record (a control message).
        func control(key: SymmetricKey, counter: UInt64) async throws -> String {
            var opener = DeviceMove.Opener(key: key, start: counter)
            var total = 0
            while true {
                guard let chunk = try await receive(max: 1024) else { throw AppFailure("The other device disconnected.") }
                total += chunk.count
                guard total <= 1024 else { throw AppFailure("The other device sent something unexpected.") }
                if let plain = try opener.add(chunk) { return String(decoding: plain, as: UTF8.self) }
            }
        }
        func close() { connection.cancel() }
    }

    static func ready(_ connection: NWConnection, queue: DispatchQueue, timeout: TimeInterval) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            let once = Once()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: once.run { done.resume() }
                case .failed(let error): once.run { done.resume(throwing: error) }
                case .cancelled: once.run { done.resume(throwing: AppFailure("The connection was closed.")) }
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { once.run { connection.cancel(); done.resume(throwing: AppFailure("The other device didn't answer.")) } }
        }
    }
    final class Once: @unchecked Sendable {
        private let lock = NSLock(); private var done = false
        func run(_ work: () -> Void) { lock.lock(); defer { lock.unlock() }; guard !done else { return }; done = true; work() }
    }

    // MARK: New device: listen for exactly one connection

    final class Listener: @unchecked Sendable {
        let listener: NWListener
        let queue = DispatchQueue(label: "p1w.move.listen")
        private var accepted: NWConnection?
        private var waiter: CheckedContinuation<NWConnection, Error>?
        private let lock = NSLock()
        var port: UInt16 { listener.port?.rawValue ?? 0 }

        init() throws {
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = false
            listener = try NWListener(using: parameters)
        }
        /// Starts listening; returns once a port is assigned. Gives up after 25 seconds (for example when local
        /// network access is turned off for this app), so the move can still go ahead by QR code.
        func start() async throws {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                let once = Once()
                queue.asyncAfter(deadline: .now() + 25) { [listener] in once.run { listener.cancel(); done.resume(throwing: AppFailure("Local network isn't available.")) } }
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready: once.run { done.resume() }
                    case .failed(let error): once.run { done.resume(throwing: error) }
                    case .cancelled: once.run { done.resume(throwing: AppFailure("Stopped.")) }
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in self?.take(connection) }
                listener.start(queue: queue)
            }
        }
        private func take(_ connection: NWConnection) {
            lock.lock()
            guard accepted == nil else { lock.unlock(); connection.cancel(); return }  // only the first connection
            accepted = connection
            let waiting = waiter; waiter = nil
            lock.unlock()
            listener.cancel()
            waiting?.resume(returning: connection)
        }
        /// Waits for the old device to connect.
        func next() async throws -> Channel {
            let connection: NWConnection = try await withCheckedThrowingContinuation { done in
                lock.lock()
                if let accepted { lock.unlock(); done.resume(returning: accepted); return }
                waiter = done
                lock.unlock()
            }
            try await DeviceMoveLink.ready(connection, queue: queue, timeout: 15)
            return Channel(connection, queue: queue)
        }
        func stop() {
            listener.cancel()
            lock.lock(); let waiting = waiter; waiter = nil; let open = accepted; lock.unlock()
            waiting?.resume(throwing: AppFailure("Stopped."))
            open?.cancel()
        }
    }

    // MARK: Old device: connect to the address in the offer

    static func connect(_ offer: DeviceMove.Offer) async throws -> Channel {
        var last: Error = AppFailure("The new device couldn't be reached on this Wi-Fi.")
        for endpoint in offer.endpoints {
            let parts = endpoint.split(separator: ":")
            guard parts.count == 2, DeviceMove.privateIPv4(String(parts[0])), let number = UInt16(parts[1]), let port = NWEndpoint.Port(rawValue: number) else { continue }
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = false
            let connection = NWConnection(host: NWEndpoint.Host(String(parts[0])), port: port, using: parameters)
            let queue = DispatchQueue(label: "p1w.move.connect")
            do {
                // Long enough for the person to answer iOS's one-time "find devices on your local network" question.
                try await ready(connection, queue: queue, timeout: 25)
                return Channel(connection, queue: queue)
            } catch { last = error; connection.cancel() }
        }
        throw last
    }
}
