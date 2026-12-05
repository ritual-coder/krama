import Foundation

/// Single shared blocking HTTP helper used by `OSCQueryClient`, `MCPHostClient`,
/// `MCPRegistryClient`, and OpenAPI bridges (`KRAMA_SPEC.md` Phase 10, audit #6 & #7).
///
/// Always cancels the underlying `URLSessionDataTask` and throws on timeout so hanging servers
/// never masquerade as empty/null successes or leak background tasks.
/// Intended to be called from off-main background tasks (via `CommandRegistry.registerAsync`).
public enum SyncHTTP {
    public enum HTTPError: Error, LocalizedError, Equatable {
        case timedOut(String)
        case transport(String)
        case badStatus(code: Int, body: String)

        public var errorDescription: String? {
            switch self {
            case .timedOut(let m): return "HTTP request timed out: \(m)"
            case .transport(let m): return "HTTP request failed: \(m)"
            case .badStatus(let code, let body):
                return body.isEmpty ? "HTTP \(code)" : "HTTP \(code): \(body)"
            }
        }
    }

    public struct Result: Sendable {
        public var data: Data
        public var response: HTTPURLResponse?
    }

    /// Executes `request` synchronously with a hard timeout, cancelling the task on timeout.
    public static func send(_ request: URLRequest, timeout: TimeInterval = 10.0) throws -> Result {
        var req = request
        if req.timeoutInterval <= 0 || req.timeoutInterval > timeout {
            req.timeoutInterval = timeout
        }
        let sem = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            var data: Data?
            var response: URLResponse?
            var error: Error?
        }
        let box = Box()
        let task = URLSession.shared.dataTask(with: req) { data, resp, err in
            box.data = data
            box.response = resp
            box.error = err
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            task.cancel()
            throw HTTPError.timedOut(req.url?.absoluteString ?? "request")
        }
        if let err = box.error {
            if let urlErr = err as? URLError, urlErr.code == .timedOut {
                throw HTTPError.timedOut(req.url?.absoluteString ?? "request")
            }
            throw HTTPError.transport(err.localizedDescription)
        }
        return Result(data: box.data ?? Data(), response: box.response as? HTTPURLResponse)
    }

    /// Convenience `GET` helper that enforces 2xx HTTP status when an HTTP response is received.
    public static func get(url: URL, accept: String = "application/json", timeout: TimeInterval = 5.0) throws -> Data {
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "GET"
        req.setValue(accept, forHTTPHeaderField: "Accept")
        let res = try send(req, timeout: timeout)
        if let http = res.response, !(200...299).contains(http.statusCode) {
            throw HTTPError.badStatus(code: http.statusCode, body: String(decoding: res.data, as: UTF8.self))
        }
        return res.data
    }
}
