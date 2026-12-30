import Foundation
#if os(macOS)
import CryptoKit
import Network
#endif

// The daemon version command reports socket availability. Only the server
// knows whether its Remote Control connection is live.
struct CodexRemoteControl {
    static func request(_ path: String, _ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        #if os(macOS)
        let connection = NWConnection(to: .unix(path: path), using: .tcp)
        let queue = DispatchQueue(label: "herdofmacs.codex.request")
        connection.start(queue: queue)
        defer { connection.cancel() }
        queue.asyncAfter(deadline: .now() + 5) { connection.cancel() }
        let client = CodexRemoteControl(connection: connection)
        try await client.upgrade()
        try client.send(#"{"method":"initialize","id":1,"params":{"clientInfo":{"name":"herdofmacs","version":"1"},"capabilities":{"experimentalApi":true}}}"#)
        _ = try await client.response(id: 1)
        try client.send(#"{"method":"initialized"}"#)
        let request = try JSONSerialization.data(withJSONObject: ["method": method, "id": 2, "params": params], options: .withoutEscapingSlashes)
        try client.send(String(decoding: request, as: UTF8.self))
        return try await client.response(id: 2)
        #else
        throw VitalsError("Codex session control requires macOS.")
        #endif
    }

    #if os(macOS)
    private let connection: NWConnection
    private static let invalidReply = VitalsError("Invalid Codex app-server response.")

    // macOS's WebSocket client requires a URL. Codex accepts the RFC 6455
    // handshake on a Unix socket with localhost as the HTTP host.
    private func upgrade() async throws {
        let key = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        let request = "GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" +
            "Sec-WebSocket-Key: \(key)\r\nSec-WebSocket-Version: 13\r\n\r\n"
        connection.send(content: Data(request.utf8), completion: .idempotent)
        var header = Data()
        while !header.suffix(4).elementsEqual("\r\n\r\n".utf8) {
            guard header.count < 8192 else { throw Self.invalidReply }
            header += try await receive(1, maximum: 8192 - header.count)
        }
        let lines = String(decoding: header, as: UTF8.self).components(separatedBy: "\r\n")
        let challenge = Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
        let accept = Data(Insecure.SHA1.hash(data: challenge)).base64EncodedString()
        let acceptHeader = "sec-websocket-accept: "
        guard lines.first?.hasPrefix("HTTP/1.1 101 ") == true,
              lines.contains(where: { $0.lowercased().hasPrefix(acceptHeader) && $0.dropFirst(acceptHeader.count) == accept })
        else { throw Self.invalidReply }
    }

    private func send(_ message: String) throws {
        let bytes = message.utf8
        guard let size = UInt8(exactly: bytes.count) else { throw Self.invalidReply }
        let mask = (0..<4).map { _ in UInt8.random(in: 0...255) }
        var frame: [UInt8] = size < 126 ? [0x81, 0x80 | size] : [0x81, 0xfe, 0, size]
        frame += mask
        for (i, byte) in bytes.enumerated() { frame.append(byte ^ mask[i % 4]) }
        connection.send(content: Data(frame), completion: .idempotent)
    }

    private func response(id: Int) async throws -> [String: Any] {
        // Codex can send notifications before the response. Accept only
        // complete text frames up to 65535 bytes.
        for _ in 0..<32 {
            let header = try await receive(2)
            guard header[0] == 0x81, header[1] < 127 else { throw Self.invalidReply }
            var size = Int(header[1])
            if size == 126 {
                let length = try await receive(2)
                size = Int(length[0]) * 256 + Int(length[1])
            }
            guard size > 0 else { throw Self.invalidReply }
            let payload = try await receive(size)
            guard let message = try JSONSerialization.jsonObject(with: payload) as? [String: Any] else { throw Self.invalidReply }
            guard message["id"] as? Int == id else { continue }
            guard let result = message["result"] as? [String: Any] else { throw Self.invalidReply }
            return result
        }
        throw Self.invalidReply
    }

    private func receive(_ minimum: Int, maximum: Int? = nil) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: minimum, maximumLength: maximum ?? minimum) { data, _, _, error in
                guard error == nil, let data, data.count >= minimum else {
                    continuation.resume(throwing: Self.invalidReply)
                    return
                }
                continuation.resume(returning: data)
            }
        }
    }
    #endif
}
