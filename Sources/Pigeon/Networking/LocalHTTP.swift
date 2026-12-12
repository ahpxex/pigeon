import Foundation
import Network

/// The minimal HTTP/1.1 that Pigeon's local servers speak — the agent
/// server (TCP, shell hooks), the driver (TCP, tests) and the control
/// server (unix socket, `pigeon` CLI). One request per connection, no
/// keep-alive, bodies by Content-Length only.
///
/// Parsing runs before any authentication, on bytes any local process
/// can send, so it never traps and refuses anything ambiguous: duplicate
/// headers (two Hosts, two Content-Lengths), Transfer-Encoding request
/// bodies, oversized heads or bodies.
enum LocalHTTP {
    struct Request {
        var method: String
        /// Path without the query string.
        var path: String
        var query: [String: String]
        /// Lowercased names; each appears at most once.
        var headers: [String: String]
        var body: Data
    }

    enum Parse {
        case incomplete
        case invalid(status: Int, reason: String)
        case complete(Request)
    }

    static let maxHeadBytes = 16 * 1024

    /// Parse a buffered request. `.incomplete` means read more; anything
    /// `.invalid` can never become valid.
    static func parse(_ data: Data, maxBodyBytes: Int) -> Parse {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else {
            return data.count > maxHeadBytes
                ? .invalid(status: 431, reason: "request head too large")
                : .incomplete
        }
        guard headerEnd.lowerBound - data.startIndex <= maxHeadBytes else {
            return .invalid(status: 431, reason: "request head too large")
        }
        guard let head = String(data: data[..<headerEnd.lowerBound], encoding: .utf8) else {
            return .invalid(status: 400, reason: "request head is not UTF-8")
        }
        let lines = head.components(separatedBy: "\r\n")
        let requestLine = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3, !requestLine[0].isEmpty, requestLine[1].hasPrefix("/"),
              requestLine[2].hasPrefix("HTTP/1.")
        else {
            return .invalid(status: 400, reason: "malformed request line")
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                return .invalid(status: 400, reason: "malformed header line")
            }
            let name = line[..<colon].lowercased()
            guard !name.isEmpty, !name.contains(" ") else {
                return .invalid(status: 400, reason: "malformed header name")
            }
            guard headers[name] == nil else {
                return .invalid(status: 400, reason: "duplicate header: \(name)")
            }
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if headers["transfer-encoding"] != nil {
            return .invalid(status: 501, reason: "Transfer-Encoding request bodies are not supported")
        }

        var contentLength = 0
        if let raw = headers["content-length"] {
            // Digits only: Int() would also take "+5", which other
            // parsers may read differently.
            guard !raw.isEmpty, raw.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
                  let length = Int(raw)
            else {
                return .invalid(status: 400, reason: "invalid Content-Length")
            }
            guard length <= maxBodyBytes else {
                return .invalid(status: 413, reason: "request body too large")
            }
            contentLength = length
        }
        let bodyStart = headerEnd.upperBound
        guard data.endIndex - bodyStart >= contentLength else { return .incomplete }

        let target = String(requestLine[1])
        var path = target
        var query: [String: String] = [:]
        if let mark = target.firstIndex(of: "?") {
            path = String(target[..<mark])
            for pair in target[target.index(after: mark)...].split(separator: "&") {
                let parts = pair.split(separator: "=", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let key = parts[0].removingPercentEncoding ?? String(parts[0])
                query[key] = parts[1].replacingOccurrences(of: "+", with: " ")
                    .removingPercentEncoding ?? String(parts[1])
            }
        }
        return .complete(Request(
            method: String(requestLine[0]),
            path: path,
            query: query,
            headers: headers,
            body: data.subdata(in: bodyStart..<(bodyStart + contentLength))))
    }

    // MARK: Responses

    struct Response {
        var status: Int
        var contentType: String?
        var body: Data

        init(status: Int = 200, contentType: String? = nil, body: Data = Data()) {
            self.status = status
            self.contentType = contentType
            self.body = body
        }

        init(status: Int = 200, json object: Any) {
            self.init(
                status: status,
                contentType: "application/json",
                body: (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data())
        }

        init(status: Int = 200, text: String) {
            self.init(status: status, contentType: "text/plain; charset=utf-8", body: Data(text.utf8))
        }

        init(status: Int, error message: String) {
            self.init(status: status, json: ["error": message])
        }

        /// Full response with Content-Length and `Connection: close`.
        var serialized: Data {
            var head = "HTTP/1.1 \(status) \(LocalHTTP.reasonPhrase(status))\r\n"
            if let contentType { head += "Content-Type: \(contentType)\r\n" }
            head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            var data = Data(head.utf8)
            data.append(body)
            return data
        }
    }

    /// Head of a chunked (streamed) 200 response.
    static func chunkedHead(contentType: String) -> Data {
        Data(("HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\n"
            + "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n").utf8)
    }

    static func chunk(_ payload: Data) -> Data {
        var frame = Data(String(format: "%X\r\n", payload.count).utf8)
        frame.append(payload)
        frame.append(Data("\r\n".utf8))
        return frame
    }

    static let lastChunk = Data("0\r\n\r\n".utf8)

    static func reasonPhrase(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 413: return "Content Too Large"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 501: return "Not Implemented"
        case 503: return "Service Unavailable"
        default: return "Status \(status)"
        }
    }

    // MARK: NWConnection transport

    /// Read one request from a TCP connection. `handler` gets the parsed
    /// request; malformed or oversized requests are answered with their
    /// error status and closed here, and a connection that closes or
    /// stalls before sending a full request is dropped.
    static func receiveRequest(
        on connection: NWConnection,
        maxBodyBytes: Int,
        timeout: TimeInterval = 10,
        queue: DispatchQueue,
        handler: @escaping (Request) -> Void
    ) {
        let deadline = DispatchWorkItem { connection.cancel() }
        queue.asyncAfter(deadline: .now() + timeout, execute: deadline)
        receive(on: connection, buffer: Data(), maxBodyBytes: maxBodyBytes) { request in
            deadline.cancel()
            handler(request)
        }
    }

    private static func receive(
        on connection: NWConnection, buffer: Data, maxBodyBytes: Int,
        handler: @escaping (Request) -> Void
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            data, _, complete, error in
            guard error == nil else {
                connection.cancel()
                return
            }
            var buffer = buffer
            if let data { buffer.append(data) }
            switch parse(buffer, maxBodyBytes: maxBodyBytes) {
            case .complete(let request):
                handler(request)
            case .invalid(let status, let reason):
                send(Response(status: status, text: reason + "\n"), on: connection)
            case .incomplete:
                if complete {
                    connection.cancel()
                } else {
                    receive(on: connection, buffer: buffer, maxBodyBytes: maxBodyBytes, handler: handler)
                }
            }
        }
    }

    /// Send a complete response, then close.
    static func send(_ response: Response, on connection: NWConnection) {
        connection.send(content: response.serialized, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
