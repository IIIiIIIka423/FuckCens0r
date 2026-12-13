//  HTTPParser.swift
//  FuckCensorProxy — минимальный парсер/сериализатор HTTP/1.1.
//
//  Поддерживает Content-Length и Transfer-Encoding: chunked (декодирование). Этого
//  достаточно для ответов api.music.yandex.net (JSON с Content-Length, либо chunked).
//  HTTP/2 принудительно не используем: upstream-соединение форсирует ALPN "http/1.1".

import Foundation

struct HTTPRequest {
    var method: String
    var path: String            // путь + query
    var headers: [String: String]
    var body: Data

    func header(_ k: String) -> String? { headers[k.lowercased()] }

    func serialize() -> Data {
        var s = "\(method) \(path) HTTP/1.1\r\n"
        for (k, v) in headers { s += "\(k): \(v)\r\n" }
        s += "\r\n"
        var d = Data(s.utf8); d.append(body); return d
    }

    /// Разбор из буфера. Полного запроса нет — nil, данные оставлены в буфере.
    static func parse(from buffer: inout Data) -> HTTPRequest? {
        guard let headEnd = DERSearch.range(of: "\r\n\r\n", in: buffer) else { return nil }
        let head = String(data: buffer.subdata(in: 0..<headEnd.lowerBound), encoding: .utf8) ?? ""
        let lines = head.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let i = line.firstIndex(of: ":") {
                let k = String(line[..<i]).trimmingCharacters(in: .whitespaces).lowercased()
                let v = String(line[line.index(after: i)...]).trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }
        let bodyStart = headEnd.upperBound
        let declared = Int(headers["content-length"] ?? "") ?? 0
        if buffer.count - bodyStart < declared { return nil }
        let body = declared > 0 ? buffer.subdata(in: bodyStart..<bodyStart + declared) : Data()
        buffer.removeSubrange(0..<bodyStart + declared)
        return HTTPRequest(method: String(parts[0]), path: String(parts[1]), headers: headers, body: body)
    }
}

struct HTTPResponse {
    var status: Int
    var headers: [String: String]
    var body: Data

    func header(_ k: String) -> String? { headers[k.lowercased()] }
    mutating func setHeader(_ k: String, _ v: String) { headers[k.lowercased()] = v }

    func serialize() -> Data {
        let reason = Self.reasons[status] ?? "OK"
        var s = "HTTP/1.1 \(status) \(reason)\r\n"
        for (k, v) in headers { s += "\(k): \(v)\r\n" }
        if headers["content-length"] == nil { s += "Content-Length: \(body.count)\r\n" }
        s += "\r\n"
        var d = Data(s.utf8); d.append(body); return d
    }

    static func parse(from buffer: inout Data, lenient: Bool = false) -> HTTPResponse? {
        guard let headEnd = DERSearch.range(of: "\r\n\r\n", in: buffer) else { return nil }
        let head = String(data: buffer.subdata(in: 0..<headEnd.lowerBound), encoding: .utf8) ?? ""
        let lines = head.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let i = line.firstIndex(of: ":") {
                let k = String(line[..<i]).trimmingCharacters(in: .whitespaces).lowercased()
                let v = String(line[line.index(after: i)...]).trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }
        let bodyStart = headEnd.upperBound
        let isChunked = (headers["transfer-encoding"] ?? "").lowercased().contains("chunked")
        if isChunked {
            if let end = DERSearch.range(of: "0\r\n\r\n", in: buffer, startingAt: bodyStart) {
                let raw = buffer.subdata(in: bodyStart..<end.upperBound)
                let body = decodeChunked(raw)
                buffer.removeSubrange(0..<end.upperBound)
                return HTTPResponse(status: status, headers: headers, body: body)
            }
            return lenient ? HTTPResponse(status: status, headers: headers, body: buffer.subdata(in: bodyStart..<buffer.count)) : nil
        }
        let declared = Int(headers["content-length"] ?? "") ?? 0
        if declared == 0 {
            buffer.removeSubrange(0..<bodyStart)
            return HTTPResponse(status: status, headers: headers, body: Data())
        }
        if buffer.count - bodyStart < declared {
            return lenient ? HTTPResponse(status: status, headers: headers, body: buffer.subdata(in: bodyStart..<buffer.count)) : nil
        }
        let body = buffer.subdata(in: bodyStart..<bodyStart + declared)
        buffer.removeSubrange(0..<bodyStart + declared)
        return HTTPResponse(status: status, headers: headers, body: body)
    }

    static let reasons: [Int: String] = [
        200: "OK", 400: "Bad Request", 404: "Not Found", 502: "Bad Gateway",
    ]
}

// MARK: - Вспомогательные функции поиска в Data и декодирования chunked

enum DERSearch {
    static func range(of needle: String, in data: Data, startingAt: Int = 0) -> Range<Int>? {
        let bytes = Array(needle.utf8)
        guard !bytes.isEmpty else { return nil }
        let count = data.count
        if count - startingAt < bytes.count { return nil }
        let arr = [UInt8](data)
        outer: for i in startingAt...(count - bytes.count) {
            for j in 0..<bytes.count { if arr[i + j] != bytes[j] { continue outer } }
            return i..<(i + bytes.count)
        }
        return nil
    }
}

private func decodeChunked(_ data: Data) -> Data {
    var out = Data()
    var pos = data.startIndex
    while pos < data.endIndex {
        guard let crlf = DERSearch.range(of: "\r\n", in: data, startingAt: pos - data.startIndex) else { break }
        let sizeStr = String(data: data.subdata(in: pos..<data.startIndex + crlf.lowerBound), encoding: .ascii) ?? ""
        let size = Int(sizeStr.trimmingCharacters(in: .whitespaces), radix: 16) ?? 0
        let chunkStart = data.startIndex + crlf.upperBound
        if size == 0 { break }
        out.append(data.subdata(in: chunkStart..<chunkStart + size))
        pos = chunkStart + size + 2
    }
    return out
}
