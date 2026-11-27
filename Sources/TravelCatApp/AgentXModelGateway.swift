import Foundation
import TravelStorage
@preconcurrency import Network

private final class AgentXGatewayNoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// A disposable, single-submission gateway. The desktop owns its lifetime under the root lease.
@MainActor
final class AgentXModelGateway {
    enum Failure: Error { case unauthorized, invalidRequest, unavailable }
    private(set) var token = UUID().uuidString.lowercased() + UUID().uuidString.lowercased()
    let toolToken = UUID().uuidString.lowercased() + UUID().uuidString.lowercased()
    private let tools: AgentXToolBroker?
    private let onTurn: (String) throws -> Void
    private var turns = 0
    private var pendingTool: (call: AgentXGatewaySSE.ToolCall, approvalID: String)?
    private var seenToolIDs = Set<String>()
    private var turnMessages: [[String: Any]] = []
    private var continuation: [[String: Any]]?
    let path: String
    private let permission: AgentXExecutionPolicy
    private let runID: String
    private let provider: AgentXProvider
    private let binding: AgentXGatewayConfiguration.Binding
    private let credential: () throws -> String?
    private let now: () -> Date
    private let beforeSubmit: () throws -> Void
    private let onUsage: (Int, Int) throws -> Void
    private let onComplete: (Bool) throws -> Void
    private let onClose: () throws -> Void
    private(set) var budgetFailure: String?
    private let expires: Date
    private let listener: NWListener
    private let session: URLSession
    private var used = false
    private var closed = false
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var transfers: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var deadline: Task<Void, Never>?
    private var readiness: CheckedContinuation<String, Error>?
    private var responseSecret = ""

    init(appID: String, runID: String, provider: AgentXProvider, binding: AgentXGatewayConfiguration.Binding, permission: AgentXExecutionPolicy,
         credential: @escaping () throws -> String?, now: @escaping () -> Date = { Date() },
         beforeSubmit: @escaping () throws -> Void = {}, onUsage: @escaping (Int, Int) throws -> Void = { _, _ in },
         onComplete: @escaping (Bool) throws -> Void = { _ in }, onClose: @escaping () throws -> Void = {},
         tools: AgentXToolBroker? = nil, onTurn: @escaping (String) throws -> Void = { _ in }) throws {
        guard permission.appID == appID else { throw Failure.invalidRequest }
        self.permission = permission; self.runID = runID
        self.tools = tools; self.onTurn = onTurn
        try AgentXPackageFiles.validateID(appID); try AgentXPackageFiles.validateID(runID)
        guard binding.providerID == provider.id, provider.serviceProtocol == .openAICompatible,
              let url = URLComponents(string: provider.baseURL),
              url.scheme == "https" || (url.scheme == "http" && ["127.0.0.1", "[::1]"].contains(url.host)),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil, !provider.baseURL.contains("\\"),
              !provider.baseURL.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { throw Failure.invalidRequest }
        self.beforeSubmit = beforeSubmit; self.onUsage = onUsage; self.onComplete = onComplete; self.onClose = onClose
        self.provider = provider; self.binding = binding; self.credential = credential; self.now = now
        expires = now().addingTimeInterval(tools == nil ? Double(binding.timeoutSeconds) : 300)
        path = "/v1/apps/\(appID)/runs/\(runID)/chat/completions"
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = Double(binding.timeoutSeconds)
        configuration.timeoutIntervalForResource = Double(binding.timeoutSeconds)
        configuration.urlCache = nil; configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false; configuration.urlCredentialStorage = nil
        configuration.connectionProxyDictionary = [:]
        session = URLSession(configuration: configuration, delegate: AgentXGatewayNoRedirect(), delegateQueue: nil)
    }

    func start() async throws -> String {
        try Task.checkCancellation()
        guard !closed, now() < expires else { throw Failure.unavailable }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                readiness = continuation
                listener.stateUpdateHandler = { [self] state in
                    MainActor.assumeIsolated {
                        switch state {
                        case .ready:
                            if let port = listener.port, let continuation = readiness {
                                readiness = nil
                                continuation.resume(returning: "http://127.0.0.1:\(port.rawValue)" + String(path.dropLast("/chat/completions".count)))
                            }
                        case .failed, .cancelled: close()
                        default: break
                        }
                    }
                }
                listener.newConnectionHandler = { [self] connection in
                    MainActor.assumeIsolated {
                        guard !closed, connections.count < 4 else { connection.cancel(); return }
                        let id = ObjectIdentifier(connection)
                        connections[id] = connection
                        connection.stateUpdateHandler = { [weak self] state in
                            MainActor.assumeIsolated {
                                switch state {
                                case .cancelled, .failed:
                                    self?.transfers.removeValue(forKey: id)?.cancel()
                                    self?.connections.removeValue(forKey: id)
                                default: break
                                }
                            }
                        }
                        connection.start(queue: .main)
                        receive(connection, buffer: Data())
                    }
                }
                listener.start(queue: .main)
                let duration = max(0, expires.timeIntervalSince(now()))
                deadline = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(duration))
                    if !Task.isCancelled { self?.close() }
                }
            }
        } onCancel: { Task { @MainActor in self.close() } }
    }

    func close() {
        guard !closed else { return }
        closed = true; used = true; responseSecret = ""
        let continuation = readiness; readiness = nil
        continuation?.resume(throwing: Failure.unavailable)
        deadline?.cancel(); deadline = nil
        listener.stateUpdateHandler = nil; listener.newConnectionHandler = nil; listener.cancel()
        session.invalidateAndCancel()
        for task in transfers.values { task.cancel() }; transfers.removeAll()
        for connection in connections.values { connection.cancel() }; connections.removeAll()
        do { try tools?.close() } catch { rememberBudgetFailure(error) }
        do { try onClose() } catch { rememberBudgetFailure(error) }
    }

    private func rememberBudgetFailure(_ error: Error) {
        budgetFailure = (error as? AgentXBudgetFailure)?.errorDescription ?? AgentXBudgetFailure.unavailable.errorDescription
    }

    /// Called without suspension: reservation and credential resolution cannot race another request.
    func upstreamRequest(path: String, token: String, body: Data) throws -> URLRequest {
        guard !closed, !used, now() < expires, path == self.path, token == self.token else { throw Failure.unauthorized }
        try StrictJSONPreflight.validate(body)
        let allowed: Set<String> = ["model", "messages", "stream", "stream_options", "max_tokens", "max_completion_tokens", "temperature", "top_p", "store"]
        guard turns < (tools == nil ? 1 : 8), body.count <= binding.maxRequestBytes,
              let fields = try? StrictJSONPreflight.objectMembers(body),
              Set(fields.keys).isSubset(of: tools == nil ? allowed : allowed.union(["tools", "tool_choice", "parallel_tool_calls"])),
              let input = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              input["model"] as? String == binding.model, fields["stream"] == Data("true".utf8),
              let messages = input["messages"] as? [[String: Any]], !messages.isEmpty, messages.count <= 512,
              messages.allSatisfy({ message in
                  Self.validMessage(message, allowTools: tools != nil)
              }) else { throw Failure.invalidRequest }
        if let continuation {
            guard try Self.messageBytes(messages) == Self.messageBytes(continuation) else { throw Failure.invalidRequest }
        }
        turnMessages = continuation ?? messages
        // Reconstruct the provider request; caller-selected headers, URL, tools and model never pass through.
        var normalized: [String: Any] = ["model": binding.model, "messages": turnMessages, "stream": true,
            "stream_options": ["include_usage": true], "max_tokens": binding.maxOutputTokens]
        if tools != nil { normalized["tools"] = AgentXToolBroker.definitions; normalized["parallel_tool_calls"] = false }
        let encoded = try JSONSerialization.data(withJSONObject: normalized)
        guard encoded.count <= binding.maxRequestBytes else { throw Failure.invalidRequest }
        // Trusted denial is durable before credentials, budget or URLSession submission.
        try permission.requireNetwork(provider.baseURL, runID: runID)
        used = true; turns += 1
        if tools != nil { self.token = UUID().uuidString.lowercased() + UUID().uuidString.lowercased() }
        try onTurn(turns == 1 ? runID : UUID().uuidString.lowercased())
        let secret = try credential() ?? ""
        guard secret.utf8.count <= 8192, !secret.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
              !provider.isOpenRouter || !secret.isEmpty else { throw Failure.unavailable }
        responseSecret = secret
        guard let url = URL(string: provider.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/chat/completions") else { throw Failure.invalidRequest }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"; request.httpBody = encoded
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if !secret.isEmpty { request.setValue("Bearer " + secret, forHTTPHeaderField: "Authorization") }
        // The reservation must be durably committed before URLSession can submit.
        do { try beforeSubmit() } catch { rememberBudgetFailure(error); throw error }
        return request
    }

    private static func validMessage(_ message: [String: Any], allowTools: Bool) -> Bool {
        guard let role = message["role"] as? String else { return false }
        if role == "tool" {
            return allowTools && Set(message.keys) == Set(["role", "content", "tool_call_id"]) && message["tool_call_id"] is String && message["content"] is String
        }
        guard ["system", "developer", "user", "assistant"].contains(role),
              Set(message.keys).isSubset(of: allowTools && role == "assistant" ? ["role", "content", "tool_calls"] : ["role", "content"]) else { return false }
        if let calls = message["tool_calls"] {
            guard let calls = calls as? [[String: Any]], calls.count == 1, let call = calls.first,
                  Set(call.keys) == Set(["id", "type", "function"]), call["id"] is String, call["type"] as? String == "function",
                  let function = call["function"] as? [String: String], Set(function.keys) == Set(["name", "arguments"]),
                  let name = function["name"], let args = function["arguments"],
                  (try? AgentXToolArguments(tool: name, data: Data(args.utf8))) != nil else { return false }
        }
        // Pi may encode text as OpenAI text parts; no image/URL fields may pass.
        if message["content"] == nil || message["content"] is NSNull { return role == "assistant" && message["tool_calls"] != nil }
        if message["content"] is String { return true }
        guard let parts = message["content"] as? [[String: String]] else { return false }
        return parts.allSatisfy { Set($0.keys) == Set(["type", "text"]) && $0["type"] == "text" }
    }

    private static func messageBytes(_ messages: [[String: Any]]) throws -> Data {
        let normalized = try messages.map { source -> [String: Any] in
            var message = source
            if let parts = source["content"] as? [[String: String]] { message["content"] = parts.map { $0["text"] ?? "" }.joined() }
            if source["content"] == nil || source["content"] is NSNull { message["content"] = "" }
            if let calls = source["tool_calls"] as? [[String: Any]] {
                message["tool_calls"] = try calls.map { raw -> [String: Any] in
                    var call = raw
                    guard let function = raw["function"] as? [String: String], let name = function["name"], let text = function["arguments"] else { throw Failure.invalidRequest }
                    let args = try AgentXToolArguments(tool: name, data: Data(text.utf8))
                    call["function"] = ["name": name, "arguments": String(decoding: args.canonical, as: UTF8.self)]
                    return call
                }
            }
            return message
        }
        return try JSONSerialization.data(withJSONObject: normalized, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    func completeTurn(_ stream: AgentXGatewaySSE) throws {
        guard !closed, used, stream.finished else { throw Failure.unavailable }
        try onComplete(stream.reportedUsage != nil && stream.usageIsFinal)
        if let call = stream.toolCalls.first, let tools {
            guard turns < 8, pendingTool == nil, seenToolIDs.count < 7, seenToolIDs.insert(call.id).inserted else { throw Failure.invalidRequest }
            pendingTool = (call, try tools.request(arguments: call.arguments))
            let encodedCall: [String: Any] = ["id": call.id, "type": "function", "function": ["name": call.arguments.tool, "arguments": String(decoding: call.arguments.canonical, as: UTF8.self)]]
            continuation = turnMessages + [["role": "assistant", "content": stream.assistantText, "tool_calls": [encodedCall]]]
        }
    }
    private func finishTool(_ result: [String: Any], callID: String) throws {
        guard let text = result["text"] as? String, continuation != nil else { throw Failure.invalidRequest }
        continuation?.append(["role": "tool", "tool_call_id": callID, "content": text])
        pendingTool = nil; used = false
    }

    func toolRequest(_ body: Data) throws -> [String: Any] {
        guard !closed, now() < expires, let tools, let pendingTool, body.count <= 131_072 else { throw Failure.unauthorized }
        try StrictJSONPreflight.validate(body)
        guard let fields = try StrictJSONPreflight.objectMembers(body), Set(fields.keys) == Set(["id", "tool", "arguments"]),
              let input = try JSONSerialization.jsonObject(with: body) as? [String: Any],
              input["id"] as? String == pendingTool.call.id, input["tool"] as? String == pendingTool.call.arguments.tool,
              let raw = fields["arguments"] else { throw Failure.invalidRequest }
        let args = try AgentXToolArguments(tool: pendingTool.call.arguments.tool, data: raw)
        guard args.hash == pendingTool.call.arguments.hash else { throw Failure.invalidRequest }
        let result: [String: Any]
        do { result = try tools.execute(id: pendingTool.approvalID, arguments: args) }
        catch {
            let failure = ["state": "failed", "text": "Tool denied or failed; execution outcome may be uncertain. Check platform audit and the target before retrying."]
            try finishTool(failure, callID: pendingTool.call.id)
            return failure
        }
        if result["state"] as? String == "completed" { try finishTool(result, callID: pendingTool.call.id) }
        return result
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [self] bytes, _, done, error in
            MainActor.assumeIsolated {
                guard !closed, error == nil, let bytes, !bytes.isEmpty else { connection.cancel(); return }
                let buffer = buffer + bytes
                do {
                    guard let separator = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                        if buffer.count > 8192 || done { reject(connection, code: 400) }
                        else { receive(connection, buffer: buffer) }
                        return
                    }
                    guard separator.lowerBound <= 8192, let text = String(data: buffer[..<separator.lowerBound], encoding: .ascii) else { throw Failure.invalidRequest }
                    let lines = text.components(separatedBy: "\r\n")
                    let line = lines[0].split(separator: " ")
                    guard line.count == 3, line[0] == "POST", line[2] == "HTTP/1.1" else { throw Failure.invalidRequest }
                    var fields: [String: String] = [:]
                    for line in lines.dropFirst() {
                        let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                        guard pair.count == 2, fields.updateValue(pair[1].trimmingCharacters(in: .whitespaces), forKey: pair[0].lowercased()) == nil else { throw Failure.invalidRequest }
                    }
                    let isTool = String(line[1]) == String(path.dropLast("/chat/completions".count)) + "/tools"
                    guard isTool ? (tools != nil && fields["authorization"] == "Bearer " + toolToken) : (fields["authorization"] == "Bearer " + token && String(line[1]) == path && !used) else { throw Failure.unauthorized }
                    guard fields["transfer-encoding"] == nil, let raw = fields["content-length"],
                          raw.wholeMatch(of: /[0-9]{1,8}/) != nil, let length = Int(raw), length <= binding.maxRequestBytes else { throw Failure.invalidRequest }
                    let body = Data(buffer[separator.upperBound...])
                    if body.count < length {
                        if done { throw Failure.invalidRequest }; receive(connection, buffer: buffer); return
                    }
                    guard body.count == length else { throw Failure.invalidRequest }
                    if isTool {
                        let result = try toolRequest(body)
                        let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
                        let header = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(data.count)\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n".utf8)
                        connection.send(content: header + data, completion: .contentProcessed { _ in connection.cancel() })
                        return
                    }
                    let request = try upstreamRequest(path: String(line[1]), token: token, body: body)
                    let id = ObjectIdentifier(connection)
                    let secret = responseSecret; responseSecret = ""
                    transfers[id] = Task { await forward(request, connection: connection, secret: secret) }
                    // A disconnected child must cancel the upstream even while no output is arriving.
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self] _, _, _, _ in
                        Task { @MainActor in self?.transfers[id]?.cancel() }
                    }
                } catch Failure.unauthorized { reject(connection, code: 401) }
                catch { reject(connection, code: 400) }
            }
        }
    }

    private func reject(_ connection: NWConnection, code: Int) {
        let message = "HTTP/1.1 \(code) Error\r\nContent-Length: 2\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n{}"
        connection.send(content: Data(message.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
    private func send(_ data: Data, connection: NWConnection) async throws {
        try Task.checkCancellation()
        if data.isEmpty { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }
    private func forward(_ request: URLRequest, connection: NWConnection, secret: String) async {
        var started = false
        defer { connection.cancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.value(forHTTPHeaderField: "Content-Type")?.lowercased().hasPrefix("text/event-stream") == true else { throw Failure.unavailable }
            let next = tools == nil ? "" : "X-AgentX-Next-Token: " + token + "\r\n"
            try await send(Data(("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nConnection: close\r\n" + next + "\r\n").utf8), connection: connection)
            started = true
            var stream = AgentXGatewaySSE(secret: secret, allowTools: tools != nil)
            var observed: AgentXGatewaySSE.Usage?
            for try await byte in bytes {
                try Task.checkCancellation()
                let output = try stream.append(byte)
                do {
                    if let usage = stream.reportedUsage, usage != observed {
                        try onUsage(usage.input, usage.output)
                        observed = usage
                    }
                    if stream.finished {
                        try completeTurn(stream)
                    }
                } catch { rememberBudgetFailure(error); throw error }
                try await send(output, connection: connection)
                if stream.finished { break }
            }
            guard stream.finished else { throw Failure.unavailable }
        } catch {
            if !started { reject(connection, code: 502) }
            // An incomplete SSE stream cannot be mistaken for a successful model response.
        }
    }
}
