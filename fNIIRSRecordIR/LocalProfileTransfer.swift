import Foundation
import Combine
import Network
import SwiftUI
import Darwin

nonisolated struct LocalTransferRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: String

    static func parse(_ data: Data) throws -> Self? {
        guard data.count <= 8_448 else { throw ProfileTransferError.invalidRequest }
        guard let boundary = data.range(of: Data("\r\n\r\n".utf8)) else {
            guard data.count <= 8_192 else { throw ProfileTransferError.invalidRequest }
            return nil
        }
        guard boundary.lowerBound <= 8_192,
              let text = String(data: data[..<boundary.lowerBound], encoding: .utf8) else {
            throw ProfileTransferError.invalidRequest
        }
        let lines = text.components(separatedBy: "\r\n")
        let first = (lines.first ?? "").split(separator: " ")
        guard first.count == 3, first[2] == "HTTP/1.1" else { throw ProfileTransferError.invalidRequest }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw ProfileTransferError.invalidRequest }
            let key = line[..<colon].lowercased()
            guard headers[key] == nil else { throw ProfileTransferError.invalidRequest }
            headers[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        guard headers["transfer-encoding"] == nil else { throw ProfileTransferError.invalidRequest }
        let length: Int
        if let header = headers["content-length"] {
            guard let count = Int(header), (0...256).contains(count) else { throw ProfileTransferError.invalidRequest }
            length = count
        } else { length = 0 }
        let body = data[boundary.upperBound...]
        guard body.count >= length else { return nil }
        guard body.count == length, let string = String(data: body, encoding: .utf8) else {
            throw ProfileTransferError.invalidRequest
        }
        return Self(method: String(first[0]), path: String(first[1]), headers: headers, body: string)
    }

    func authorized(code: String, host: String) -> Bool {
        guard method == "POST", path == "/download", headers["host"] == host,
              headers["origin"] == nil || headers["origin"] == "http://\(host)",
              headers["content-type"]?.split(separator: ";").first == "application/x-www-form-urlencoded"
        else { return false }
        return body == "code=\(code)"
    }
}

@MainActor
final class LocalProfileTransfer: ObservableObject {
    @Published private(set) var wifiAddress: String?
    @Published private(set) var address: String?
    @Published private(set) var accessCode = ""
    @Published private(set) var status = "Connect both devices to the same trusted Wi-Fi."
    @Published private(set) var preparing = false
    @Published private(set) var running = false
    @Published private(set) var expiresAt: Date?
    @Published private(set) var missingFiles: [String] = []
    @Published var errorMessage: String?
    var wifiAvailable: Bool { wifiAddress != nil }

    private let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private let queue = DispatchQueue(label: "fNIIRSRecordIR.LocalTransfer")
    private var listener: NWListener?
    private var peers: [UUID: NWConnection] = [:]
    private var handles: [UUID: FileHandle] = [:]
    private var timeouts: [UUID: Task<Void, Never>] = [:]
    private var package: ProfileDataPackage?
    private var preparation: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var generation = UUID()
    private var failures = 0

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let address = path.status == .satisfied ? Self.ipv4Address() : nil
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.running || self.preparing {
                    self.stop(message: "Wi-Fi changed or disconnected. Start a new transfer on the trusted network.")
                }
                self.wifiAddress = address
            }
        }
        monitor.start(queue: queue)
    }

    deinit { monitor.cancel() }

    nonisolated static func ipv4Address() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var entry = list
        while let current = entry {
            defer { entry = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET),
                  String(cString: current.pointee.ifa_name) == "en0" else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let value = String(cString: host)
            if !value.hasPrefix("169.254.") && !value.hasPrefix("127.") { return value }
        }
        return nil
    }

    func start(snapshot: ProfileDataSnapshot) {
        guard wifiAvailable, !preparing, !running else {
            if !wifiAvailable { errorMessage = ProfileTransferError.wifiRequired.localizedDescription }
            return
        }
        guard package == nil else {
            errorMessage = "End the previous transfer and retry temporary-file cleanup before starting again."
            return
        }
        preparing = true
        errorMessage = nil
        status = "Preparing this profile's ZIP. Keep fNIIRS RecordIR open."
        generation = UUID()
        let current = generation
        preparation = Task {
            do {
                let documents = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                let worker = Task.detached(priority: .userInitiated) {
                    try ProfileDataPackage.build(snapshot: snapshot, documents: documents)
                }
                let result = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                guard current == generation, !Task.isCancelled else {
                    try result.remove()
                    return
                }
                package = result
                missingFiles = result.missingFiles
                preparing = false
                try listen()
            } catch {
                if current == generation {
                    stop(message: "Transfer could not start.")
                    errorMessage = error.localizedDescription
                } else if !(error is CancellationError) {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func listen() throws {
        guard let wifiAddress else { throw ProfileTransferError.wifiRequired }
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .wifi
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(wifiAddress), port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        let current = generation
        accessCode = String(format: "%08d", Int.random(in: 0...99_999_999))
        failures = 0
        listener.service = NWListener.Service(name: "fNIIRS RecordIR Transfer", type: "_fniirsrecordir._tcp")
        listener.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, current == self.generation else { return }
                switch state {
                case .ready:
                    guard let port = listener.port else { return }
                    self.address = "http://\(wifiAddress):\(port.rawValue)"
                    self.running = true
                    self.expiresAt = Date.now.addingTimeInterval(600)
                    self.status = "Ready. Open the address on your computer and enter the access code."
                    self.expiry = Task { [weak self] in
                        do { try await Task.sleep(for: .seconds(600)) } catch { return }
                        self?.stop(message: "Transfer expired after 10 minutes. Start again for a new code.")
                    }
                case .failed(let error), .waiting(let error):
                    self.stop(message: "Local transfer stopped. Check Local Network permission in Settings.")
                    self.errorMessage = error.localizedDescription + " " + ProfileTransferError.serverUnavailable.localizedDescription
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor [weak self] in
                guard let self, current == self.generation, self.running, self.peers.count < 4 else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
        }
        listener.start(queue: queue)
    }

    private func accept(_ connection: NWConnection) {
        let id = UUID()
        peers[id] = connection
        armTimeout(id, seconds: 15)
        connection.start(queue: queue)
        receive(id, buffered: Data())
    }

    private func receive(_ id: UUID, buffered: Data) {
        guard let connection = peers[id] else { return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8_449 - buffered.count) { [weak self] data, _, complete, error in
            Task { @MainActor [weak self] in
                guard let self, self.peers[id] != nil else { return }
                if error != nil { self.close(id); return }
                var bytes = buffered
                if let data { bytes.append(data) }
                do {
                    if let request = try LocalTransferRequest.parse(bytes) { self.respond(id, request: request) }
                    else if complete { self.close(id) }
                    else { self.receive(id, buffered: bytes) }
                } catch {
                    self.sendText(id, status: "400 Bad Request", type: "text/plain", text: "Unsupported request.")
                }
            }
        }
    }

    private func respond(_ id: UUID, request: LocalTransferRequest) {
        guard let address, let url = URL(string: address), let host = url.host, let port = url.port,
              request.headers["host"] == "\(host):\(port)" else {
            sendText(id, status: "400 Bad Request", type: "text/plain", text: "Use the address shown on the iPhone.")
            return
        }
        if request.method == "GET", request.path == "/" {
            sendText(id, status: "200 OK", type: "text/html; charset=utf-8", text: Self.landingPage)
        } else if request.authorized(code: accessCode, host: "\(host):\(port)") {
            guard let package else { close(id); return }
            do {
                let handle = try FileHandle(forReadingFrom: package.zipURL)
                handles[id] = handle
                let size = try package.zipURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                status = "Sending ZIP to the computer. Wait for the browser to finish downloading."
                send(id, data: Self.header(status: "200 OK", type: "application/zip", length: size,
                                          extra: "Content-Disposition: attachment; filename=\"fNIIRSRecordIR-ProfileData.zip\"\r\n")) { [weak self] in
                    self?.stream(id)
                }
            } catch {
                errorMessage = "The ZIP could not be opened: \(error.localizedDescription)"
                sendText(id, status: "500 Internal Server Error", type: "text/plain", text: "Download could not start. Check the iPhone.")
            }
        } else {
            failures += 1
            if failures >= 10 {
                stop(message: "Transfer ended after too many invalid requests. Start again for a new code.")
            } else {
                sendText(id, status: "403 Forbidden", type: "text/plain", text: "Access denied. Use the current code shown on the iPhone. Return to the download page to retry.")
            }
        }
    }

    private func stream(_ id: UUID) {
        guard let handle = handles[id], peers[id] != nil else { return }
        do {
            let data = try handle.read(upToCount: 65_536) ?? Data()
            if data.isEmpty {
                finish(id)
                status = "ZIP sent to the browser. Confirm it appears in the computer's Downloads folder or chosen save location. You may download again until this transfer ends."
            } else {
                send(id, data: data) { [weak self] in self?.stream(id) }
            }
        } catch {
            errorMessage = "Download interrupted: \(error.localizedDescription)"
            close(id)
        }
    }

    private func send(_ id: UUID, data: Data, next: @escaping @MainActor () -> Void) {
        guard let connection = peers[id] else { return }
        armTimeout(id, seconds: 30)
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.peers[id] != nil else { return }
                if let error {
                    self.errorMessage = "Browser connection interrupted: \(error.localizedDescription)"
                    self.close(id)
                } else { next() }
            }
        })
    }

    private func sendText(_ id: UUID, status: String, type: String, text: String) {
        let body = Data(text.utf8)
        send(id, data: Self.header(status: status, type: type, length: body.count) + body) { [weak self] in self?.finish(id) }
    }

    private func finish(_ id: UUID) {
        peers[id]?.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            Task { @MainActor [weak self] in self?.close(id) }
        })
    }

    nonisolated static func header(status: String, type: String, length: Int, extra: String = "") -> Data {
        Data(("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(length)\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; frame-ancestors 'none'\r\n" + extra + "\r\n").utf8)
    }

    private func armTimeout(_ id: UUID, seconds: Int) {
        timeouts[id]?.cancel()
        timeouts[id] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.close(id)
        }
    }

    private func close(_ id: UUID) {
        timeouts.removeValue(forKey: id)?.cancel()
        peers.removeValue(forKey: id)?.cancel()
        if let handle = handles.removeValue(forKey: id) {
            do { try handle.close() } catch { errorMessage = "Temporary ZIP read handle could not be closed: \(error.localizedDescription)" }
        }
    }

    func stop(message: String = "Transfer ended. The download page and access code are no longer active.") {
        generation = UUID()
        preparation?.cancel()
        preparation = nil
        expiry?.cancel()
        expiry = nil
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        for id in Array(peers.keys) { close(id) }
        running = false
        preparing = false
        address = nil
        accessCode = ""
        expiresAt = nil
        status = message
        if let package {
            do { try package.remove(); self.package = nil }
            catch { errorMessage = "Temporary transfer files could not be removed: \(error.localizedDescription)" }
        }
    }

    nonisolated static let landingPage = """
    <!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width">
    <title>fNIIRS RecordIR - Local Profile Download</title>
    <style>body{font:18px system-ui;max-width:640px;margin:48px auto;padding:24px;color:#152336;background:#f7fafc}input,button{font:inherit;padding:12px;width:100%;box-sizing:border-box;margin:8px 0}button{background:#087f99;color:white;border:0;border-radius:8px}p{line-height:1.6}</style>
    <h1>fNIIRS RecordIR</h1><h2>Download profile data from your iPhone</h2>
    <p>Keep fNIIRS RecordIR open on your iPhone. Both devices must remain on the same trusted private Wi-Fi. Nothing is uploaded to a cloud server.</p>
    <p><strong>Privacy:</strong> this connection and ZIP are not encrypted. Use only a trusted private network. The access code is not an encryption password.</p>
    <form method="post" action="/download"><label for="code">Enter the temporary access code shown on the iPhone</label>
    <input id="code" name="code" required pattern="[0-9]{8}" maxlength="8" inputmode="numeric" autocomplete="off" spellcheck="false">
    <button type="submit">Download Data ZIP</button></form>
    <p>Your browser may ask where to save the ZIP, or save it automatically in Downloads. On Mac, double-click the ZIP to extract it. On Windows, right-click it and choose Extract All.</p>
    <p>After downloading, confirm the ZIP is on your computer, then tap End Transfer on the iPhone. This page expires after 10 minutes.</p>
    </html>
    """
}
