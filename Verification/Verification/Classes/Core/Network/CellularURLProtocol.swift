//
//  CellularURLProtocol.swift
//  Verification
//
//  Sends HTTP(S) requests over the cellular interface only, even while Wi-Fi is connected.
//
//  Seamless verification identifies the subscriber by the IP the carrier sees. The initiation call
//  (POST /verifications) must therefore leave the device on the same network as the later
//  targetUri GET (which `HTTPRequester` pins to `pdp_ip0`). Otherwise the backend records the
//  Wi-Fi network's IP for initiation and the carrier's IP for the callback, and the callback is denied.
//

import Foundation
import Network

final class CellularURLProtocol: URLProtocol {

    static let cellularUnavailableMessage = "Cellular network not available"

    private let queue = DispatchQueue(label: "com.sinch.verification.cellular-urlprotocol")
    private var connection: NWConnection?
    private var timeoutItem: DispatchWorkItem?
    private var buffer = Data()
    private var finished = false

    // MARK: URLProtocol

    override class func canInit(with request: URLRequest) -> Bool {
        guard let scheme = request.url?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        return request
    }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            finish(error: URLError(.badURL))
            return
        }
        let isHTTPS = url.scheme?.lowercased() == "https"
        let portValue = UInt16(url.port ?? (isHTTPS ? 443 : 80))
        guard let port = NWEndpoint.Port(rawValue: portValue) else {
            finish(error: URLError(.badURL))
            return
        }

        let parameters = isHTTPS ? NWParameters.tls : NWParameters.tcp
        parameters.requiredInterfaceType = .cellular
        // Keep traffic on the SIM even if iOS considers the cellular path expensive/constrained.
        parameters.prohibitExpensivePaths = false
        parameters.prohibitConstrainedPaths = false

        let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: parameters)
        self.connection = connection

        connection.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.sendRequest(host: host, port: portValue, isHTTPS: isHTTPS)
            case .waiting:
                // No usable cellular path (e.g. mobile data off): fail fast instead of waiting.
                self.finish(error: NSError(
                    domain: NSURLErrorDomain,
                    code: NSURLErrorDataNotAllowed,
                    userInfo: [NSLocalizedDescriptionKey: Self.cellularUnavailableMessage]
                ))
            case .failed(let error):
                self.finish(error: error)
            default:
                break
            }
        }

        let timeout = DispatchWorkItem { [weak self] in
            self?.finish(error: URLError(.timedOut))
        }
        timeoutItem = timeout
        queue.asyncAfter(deadline: .now() + max(request.timeoutInterval, 1), execute: timeout)

        connection.start(queue: queue)
    }

    override func stopLoading() {
        queue.async { [weak self] in
            self?.teardown()
        }
    }

    // MARK: Request

    private func sendRequest(host: String, port: UInt16, isHTTPS: Bool) {
        guard let url = request.url else { return }

        var target = url.path.isEmpty ? "/" : url.path
        if let query = url.query { target += "?\(query)" }

        let body = requestBody()
        let head = CellularHTTPMessage.requestHead(
            method: request.httpMethod ?? "GET",
            target: target,
            host: host,
            port: port,
            isHTTPS: isHTTPS,
            headers: request.allHTTPHeaderFields ?? [:],
            bodyLength: body.count
        )

        var payload = Data(head.utf8)
        payload.append(body)

        connection?.send(content: payload, completion: .contentProcessed { [weak self] error in
            if let error = error {
                self?.finish(error: error)
            } else {
                self?.receive()
            }
        })
    }

    /// URLSession passes bodies to custom protocols as a stream, so `httpBody` is usually nil here.
    private func requestBody() -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&chunk, maxLength: chunk.count)
            if count <= 0 { break }
            data.append(chunk, count: count)
        }
        return data
    }

    // MARK: Response

    private func receive() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self = self, !self.finished else { return }
            if let data = data, !data.isEmpty {
                self.buffer.append(data)
            }
            if let error = error {
                self.finish(error: error)
                return
            }
            if CellularHTTPMessage.isComplete(self.buffer) || isComplete {
                self.deliverResponse()
            } else {
                self.receive()
            }
        }
    }

    private func deliverResponse() {
        guard !finished else { return }
        guard let head = CellularHTTPMessage.parseHead(buffer), let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: head.statusCode, httpVersion: "HTTP/1.1", headerFields: head.headers) else {
            finish(error: URLError(.badServerResponse))
            return
        }

        finished = true
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: CellularHTTPMessage.body(of: buffer, head: head))
        client?.urlProtocolDidFinishLoading(self)
        teardown()
    }

    private func finish(error: Error) {
        queue.async { [weak self] in
            guard let self = self, !self.finished else { return }
            self.finished = true
            self.client?.urlProtocol(self, didFailWithError: error)
            self.teardown()
        }
    }

    private func teardown() {
        timeoutItem?.cancel()
        timeoutItem = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
    }
}

/// Minimal HTTP/1.1 message helpers used by `CellularURLProtocol` (kept free of I/O so they can be unit tested).
enum CellularHTTPMessage {

    struct Head: Equatable {
        let statusCode: Int
        let headers: [String: String]
        /// Offset in the received buffer at which the body starts.
        let bodyOffset: Int
    }

    /// Serializes a request head. Always asks for an identity-encoded body and closes the connection afterwards.
    static func requestHead(method: String, target: String, host: String, port: UInt16, isHTTPS: Bool,
                            headers: [String: String], bodyLength: Int) -> String {
        var headers = headers.filter { !["accept-encoding", "host", "connection", "content-length"].contains($0.key.lowercased()) }
        headers["Accept-Encoding"] = "identity"
        headers["Connection"] = "close"
        headers["Host"] = Int(port) == (isHTTPS ? 443 : 80) ? host : "\(host):\(port)"
        if bodyLength > 0 || ["POST", "PUT", "PATCH"].contains(method.uppercased()) {
            headers["Content-Length"] = String(bodyLength)
        }
        var head = "\(method) \(target) HTTP/1.1\r\n"
        for (name, value) in headers.sorted(by: { $0.key < $1.key }) { head += "\(name): \(value)\r\n" }
        return head + "\r\n"
    }

    /// Parses the status line and headers, or returns nil until the full head has been received.
    static func parseHead(_ buffer: Data) -> Head? {
        let separator = Data("\r\n\r\n".utf8)
        guard let range = buffer.range(of: separator),
              let text = String(data: buffer[buffer.startIndex..<range.lowerBound], encoding: .isoLatin1) else {
            return nil
        }
        var lines = text.components(separatedBy: "\r\n")
        let statusLine = lines.removeFirst().split(separator: " ")
        guard statusLine.count >= 2, let status = Int(statusLine[1]) else { return nil }

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[String(line[line.startIndex..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return Head(statusCode: status, headers: headers, bodyOffset: buffer.distance(from: buffer.startIndex, to: range.upperBound))
    }

    static func headerValue(_ headers: [String: String], _ name: String) -> String? {
        return headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    static func isChunked(_ head: Head) -> Bool {
        return headerValue(head.headers, "Transfer-Encoding")?.lowercased().contains("chunked") ?? false
    }

    /// Whether the buffer already holds the whole response. Without framing headers the server's close ends the response.
    static func isComplete(_ buffer: Data) -> Bool {
        guard let head = parseHead(buffer) else { return false }
        let body = Data(buffer.suffix(from: buffer.startIndex + head.bodyOffset))
        if isChunked(head) { return decodeChunked(body) != nil }
        if let length = headerValue(head.headers, "Content-Length"), let expected = Int(length) {
            return body.count >= expected
        }
        return false
    }

    /// The response body, with chunked framing removed and any bytes past `Content-Length` dropped.
    static func body(of buffer: Data, head: Head) -> Data {
        var body = Data(buffer.suffix(from: buffer.startIndex + head.bodyOffset))
        if isChunked(head) {
            return decodeChunked(body) ?? body
        }
        if let length = headerValue(head.headers, "Content-Length"), let expected = Int(length), body.count > expected {
            body = body.prefix(expected)
        }
        return body
    }

    /// Returns the decoded body, or nil while the terminating chunk has not arrived yet.
    static func decodeChunked(_ data: Data) -> Data? {
        var output = Data()
        var index = data.startIndex
        let crlf = Data("\r\n".utf8)
        while true {
            guard let lineEnd = data.range(of: crlf, options: [], in: index..<data.endIndex) else { return nil }
            let sizeText = String(data: data[index..<lineEnd.lowerBound], encoding: .ascii)?
                .split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
            guard let size = Int(sizeText, radix: 16) else { return nil }
            index = lineEnd.upperBound
            if size == 0 { return output }
            guard data.distance(from: index, to: data.endIndex) >= size + 2 else { return nil }
            output.append(data[index..<data.index(index, offsetBy: size)])
            index = data.index(index, offsetBy: size + 2)
        }
    }
}
