//  ProxyServer.swift
//  FuckCensorProxy — локальный TLS-сервер MITM.
//
//  PacketTunnelProvider перекидывает в этот сервер TCP-потоки приложения Яндекс Музыки
//  к api.music.yandex.net:443. Сервер:
//    1. терминирует TLS leaf-сертификатом (устройство доверяет CA из generate-ca.sh);
//    2. разбирает HTTP/1.1 (HTTPParser);
//    3. спрашивает YandexMusicInterceptor.plan(for:) — .respondLocally (тексты/кэш) или
//       .forwardThen (проброс к реальному api.music.yandex.net:443 + подмена ответа);
//    4. keep-alive: читает следующий запрос, пока клиент не закроет соединение.
//
//  Если TLS-handshake падает — приложение отвергло наш сертификат (cert-pinning).
//  Помечаем pinningBlocked в SharedConfig — UI покажет, что вариант B на этом устройстве
//  невозможен.

import Foundation
import Network
import Security

final class ProxyServer {
    private let secIdentity: sec_identity_t?
    private let interceptor = YandexMusicInterceptor.shared
    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    private let queue: DispatchQueue
    private var pinningReported = false

    init() {
        self.secIdentity = CertAuthority.secIdentity()
        self.queue = DispatchQueue(label: "fc.proxy.server")
    }

    func start(on queue: DispatchQueue) throws {
        guard let sid = secIdentity else { throw FCError.caGeneration("leaf sec_identity недоступен") }

        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, sid)
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, "api.music.yandex.net")
        let params = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        params.allowLocalEndpointReuse = true

        let l = try NWListener(using: params, on: .any)
        l.newConnectionHandler = { [weak self] conn in
            self?.handle(conn: conn)
        }
        l.stateUpdateHandler = { [weak self] state in
            if case .ready = state, let p = l.port?.rawValue {
                self?.port = p
                let base = "http://127.0.0.1:\(p)"
                self?.interceptor.setLocalServeBase(base)
                SharedConfig.sharedDefaults.set(false, forKey: SharedConfig.keyLastMitmError)
            }
        }
        l.start(queue: queue)
        self.listener = l
    }

    func stop() { listener?.cancel(); listener = nil }

    // MARK: - Одно соединение

    private func handle(conn: NWConnection) {
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.serveLoop(conn: conn)
            case .failed(let err):
                // TLS-handshake упал → вероятен cert-pinning
                self?.reportPinningIfNeeded(error: err)
                conn.cancel()
            default: break
            }
        }
        conn.start(queue: queue)
    }

    private func serveLoop(conn: NWConnection) {
        readRequest(conn: conn) { [weak self] req in
            guard let self = self, let req = req else {
                conn.send(content: Data("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n".utf8),
                          completion: .contentProcessed({ _ in conn.cancel() }))
                return
            }
            switch self.interceptor.plan(for: req) {
            case .respondLocally(let resp):
                self.writeAndLoop(conn: conn, resp: resp)
            case .forwardThen(let transform):
                self.forward(host: req.header("host") ?? "api.music.yandex.net", req: req) { resp in
                    let out = resp.map(transform) ?? HTTPResponse(
                        status: 502, headers: ["Content-Type": "text/plain"], body: Data("upstream failed".utf8))
                    self.writeAndLoop(conn: conn, resp: out)
                }
            }
        }
    }

    private func writeAndLoop(conn: NWConnection, resp: HTTPResponse) {
        conn.send(content: resp.serialize(), completion: .contentProcessed { [weak self] _ in
            self?.serveLoop(conn: conn)   // keep-alive
        })
    }

    // MARK: - Upstream

    private func forward(host: String, req: HTTPRequest, completion: @escaping (HTTPResponse?) -> Void) {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, host)
        // ALPN: Apple Network framework API — sec_protocol_options_add_tls_application_protocol
        // (sec_protocol_options_t, UnsafePointer<CChar>); по одному протоколу за вызов.
        // Множественного _set_tls_application_protocols в SDK НЕТ.
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
        let params = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        let upstream = NWConnection(host: .init(host), port: 443, using: params)
        upstream.stateUpdateHandler = { state in
            switch state {
            case .ready:
                upstream.send(content: req.serialize(), completion: .contentProcessed { _ in
                    self.readResponse(conn: upstream) { resp in
                        upstream.cancel()
                        completion(resp)
                    }
                })
            case .failed:
                completion(nil)
            default: break
            }
        }
        upstream.start(queue: queue)
    }

    // MARK: - Чтение HTTP

    private func readRequest(conn: NWConnection, completion: @escaping (HTTPRequest?) -> Void) {
        var buffer = Data()
        func pull() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, _, err in
                if let data = data { buffer.append(data) }
                if let _ = err { completion(nil); return }
                if let req = HTTPRequest.parse(from: &buffer) { completion(req); return }
                if buffer.isEmpty { completion(nil); return }
                pull()
            }
        }
        pull()
    }

    private func readResponse(conn: NWConnection, completion: @escaping (HTTPResponse?) -> Void) {
        var buffer = Data()
        func pull() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, err in
                if let data = data { buffer.append(data) }
                if let resp = HTTPResponse.parse(from: &buffer) { completion(resp); return }
                if isComplete || err != nil {
                    completion(HTTPResponse.parse(from: &buffer, lenient: true))
                    return
                }
                pull()
            }
        }
        pull()
    }

    // MARK: - Cert-pinning диагностика

    private func reportPinningIfNeeded(error: NWError) {
        guard !pinningReported else { return }
        pinningReported = true
        // TLS-ошибка при handshake = приложение отвергло наш сертификат.
        let msg: String
        switch error {
        case .tls(let status): msg = "TLS handshake (osStatus \(status))"
        default: msg = error.debugDescription
        }
        SharedConfig.sharedDefaults.set(msg, forKey: SharedConfig.keyLastMitmError)
        SharedConfig.sharedDefaults.set(true, forKey: SharedConfig.keyPinningBlocked)
        NSLog("[FC] возможно cert-pinning: \(msg)")
    }
}
