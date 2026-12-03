import Foundation

/// What one live stream reports; the caller posts each into the client port.
enum LiveFeedEvent {
    case opened
    case frame(id: String?, data: String)
    case closed(refused: Bool)
}

/// One `/api/events` stream the client port asked for. `cancel()` (or `deinit`) closes it and silences its reports.
final class LiveFeedStream {
    private let lock = NSLock()
    private var isCancelled = false
    private var task: Task<Void, Never>?

    var cancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isCancelled
    }

    fileprivate func attach(_ task: Task<Void, Never>) {
        lock.lock()
        self.task = task
        let stop = isCancelled
        lock.unlock()
        if stop { task.cancel() }
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let running = task
        lock.unlock()
        running?.cancel()
    }

    deinit {
        task?.cancel()
    }
}

class OrbitalAPI {
    let baseUrl: String
    private let tokenLock = NSLock()
    private var storedToken: String?

    private var authToken: String? {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        return storedToken
    }

    init(baseUrl: String = "http://localhost:3030") {
        self.baseUrl = baseUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    /// Auth hook: the signed-in session's ID token (`OrbitalAuth`), or the DEBUG launch
    /// persona's. Every request below then sends it; `nil` means anonymous requests.
    func setAuthToken(_ token: String?) {
        tokenLock.lock()
        storedToken = token
        tokenLock.unlock()
    }

    private func authorize(_ request: inout URLRequest) {
        if let authToken = authToken {
            request.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        }
    }

    /// Posts one leg the client port asked for to `POST /api/orbitals/:orbital/events` and hands back the raw answer:
    /// its HTTP status and body, undecoded. The kernel reads it (success, refusal, ended session); this never does.
    func postLeg(_ leg: KernelServerLeg, orbital: String, completion: @escaping (KernelLegAnswer) -> Void) {
        guard let encodedOrbital = orbital.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))),
              let url = URL(string: "\(baseUrl)/api/orbitals/\(encodedOrbital)/events") else {
            completion(.unreachable(KernelLegAnswerUnreachable(message: "invalid orbital events URL")))
            return
        }
        let body: Data
        do {
            body = try JSONEncoder().encode(leg)
        } catch {
            completion(.unreachable(KernelLegAnswerUnreachable(message: "the leg did not encode: \(error)")))
            return
        }
        send(url: url, body: body, completion: completion)
    }

    /// Tells the host the program this client runs (`POST /api/orbitals/register`): the bundled resolved program file the
    /// kernel was made from, posted as it is (memory-mapped, never decoded); the kernel reads the raw answer.
    func register(programFile: URL, completion: @escaping (KernelLegAnswer) -> Void) {
        guard let url = URL(string: "\(baseUrl)/api/orbitals/register") else {
            completion(.unreachable(KernelLegAnswerUnreachable(message: "invalid register URL")))
            return
        }
        var body = Data("{\"schema\":".utf8)
        do {
            body.append(try Data(contentsOf: programFile, options: .mappedIfSafe))
        } catch {
            completion(.unreachable(KernelLegAnswerUnreachable(message: "the program file was not read: \(error)")))
            return
        }
        body.append(Data("}".utf8))
        send(url: url, body: body, completion: completion)
    }

    private func send(url: URL, body: Data, completion: @escaping (KernelLegAnswer) -> Void) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        authorize(&request)
        request.httpBody = body
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error = error {
                completion(.unreachable(KernelLegAnswerUnreachable(message: error.localizedDescription)))
                return
            }
            guard let status = (response as? HTTPURLResponse)?.statusCode else {
                completion(.unreachable(KernelLegAnswerUnreachable(message: "no HTTP response")))
                return
            }
            completion(.answered(KernelLegAnswerAnswered(status: UInt16(status), body: data.map { String(decoding: $0, as: UTF8.self) } ?? "")))
        }.resume()
    }

    /// Opens `clientId`'s live stream the web's way (`POST /api/events/ticket`, then `GET /api/events` with the ticket,
    /// resuming after `since`) and reports each frame raw: its SSE id and data text. The client port reads, orders and
    /// reopens; this only moves bytes. A stream that never opened is reported refused.
    func openFeed(clientId: String, since: String?, report: @escaping (LiveFeedEvent) -> Void) -> LiveFeedStream {
        let stream = LiveFeedStream()
        let baseUrl = self.baseUrl
        let authToken = self.authToken
        let task = Task.detached(priority: .utility) {
            func deliver(_ event: LiveFeedEvent) {
                if !stream.cancelled { report(event) }
            }
            func request(_ path: String, _ query: [URLQueryItem], method: String) -> URLRequest? {
                guard var components = URLComponents(string: "\(baseUrl)\(path)") else { return nil }
                components.queryItems = query
                guard let url = components.url else { return nil }
                var request = URLRequest(url: url)
                request.httpMethod = method
                if let authToken = authToken { request.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization") }
                return request
            }
            struct Ticket: Decodable { let ticket: String }
            var opened = false
            do {
                guard let mint = request("/api/events/ticket", [URLQueryItem(name: "clientId", value: clientId)], method: "POST") else {
                    deliver(.closed(refused: true))
                    return
                }
                let (ticketData, ticketResponse) = try await URLSession.shared.data(for: mint)
                guard let status = (ticketResponse as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else {
                    deliver(.closed(refused: true))
                    return
                }
                let ticket = try JSONDecoder().decode(Ticket.self, from: ticketData).ticket
                var query = [URLQueryItem(name: "clientId", value: clientId), URLQueryItem(name: "ticket", value: ticket)]
                if let since = since { query.append(URLQueryItem(name: "since", value: since)) }
                guard let open = request("/api/events", query, method: "GET") else {
                    deliver(.closed(refused: true))
                    return
                }
                let (bytes, response) = try await URLSession.shared.bytes(for: open)
                guard let streamStatus = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(streamStatus) else {
                    deliver(.closed(refused: true))
                    return
                }
                opened = true
                deliver(.opened)
                var line: [UInt8] = []
                var id: String?
                var data: String?
                for try await byte in bytes {
                    if byte != UInt8(ascii: "\n") {
                        line.append(byte)
                        continue
                    }
                    if line.last == UInt8(ascii: "\r") { line.removeLast() }
                    let text = String(decoding: line, as: UTF8.self)
                    line.removeAll(keepingCapacity: true)
                    if text.isEmpty {
                        if let frame = data, !frame.isEmpty { deliver(.frame(id: id, data: frame)) }
                        id = nil
                        data = nil
                    } else if text.hasPrefix("id:") {
                        let raw = text.dropFirst(3)
                        id = String(raw.hasPrefix(" ") ? raw.dropFirst() : raw)
                    } else if text.hasPrefix("data:") {
                        let raw = text.dropFirst(5)
                        let chunk = String(raw.hasPrefix(" ") ? raw.dropFirst() : raw)
                        data = data.map { "\($0)\n\(chunk)" } ?? chunk
                    }
                }
                deliver(.closed(refused: false))
            } catch {
                NSLog("[Orbital] live feed: %@", String(describing: error))
                deliver(.closed(refused: !opened))
            }
        }
        stream.attach(task)
        return stream
    }
}
