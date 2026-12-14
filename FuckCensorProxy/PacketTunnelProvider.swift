//  PacketTunnelProvider.swift
//  FuckCensorProxy (Network Extension target)
//
//  NEAppProxyProvider — точка входа расширения. Без MDM per-app-rules на личном
//  устройстве не работают, поэтому туннель захватывает весь трафик устройства, а
//  провайдер фильтрует сам: потоки к api.music.yandex.net:443 уходят на локальный
//  ProxyServer (MITM + подмена ответов Яндекс Музыки), ВСЁ остальное (другие хосты
//  ЯМ, другие приложения, аудио-CDN) — plain-pipe к реальному адресату, без изменений.
//  Пользователь включает/выключает туннель тумблером в контейнерном приложении:
//  выключил — Яндекс Музыка работает как обычно, FuckCensor ничего не трогает.
//
//  Требует entitlement com.apple.developer.networking.networkextension (App Proxy) —
//  только платный Apple Developer ($99/год). См. README.md.

import Foundation
import NetworkExtension
import Network

final class PacketTunnelProvider: NEAppProxyProvider {

    private var proxyServer: ProxyServer?
    private var plainPipes: [ObjectIdentifier: PlainPipe] = [:]
    private let queue = DispatchQueue(label: "fc.proxy.provider")

    override func start(options: [String: NSObject]?, completionHandler: @escaping (Bool) -> Void) {
        // 1. Движок подмены + синхронизация базы (кэш уже подгружен EngineProvider.shared).
        EngineProvider.shared.dataClient.start()

        // 2. Поднимаем локальный MITM-сервер (TLS с leaf из CertAuthority — openssl-сертификаты
        //    из bundle, fallback на RootCA runtime-генерацию).
        let server = ProxyServer()
        do {
            try server.start(on: queue)
            self.proxyServer = server
            SharedConfig.sharedDefaults.set(true, forKey: SharedConfig.keyProxyStarted)
            SharedConfig.sharedDefaults.set(false, forKey: SharedConfig.keyPinningBlocked)
            NSLog("[FC] ProxyServer запущен на 127.0.0.1:\(server.port)")
        } catch {
            SharedConfig.sharedDefaults.set(error.localizedDescription, forKey: SharedConfig.keyLastMitmError)
            NSLog("[FC] ProxyServer не стартовал: \(error.localizedDescription). Работаем как plain-прокси.")
        }
        completionHandler(true)
    }

    override func stop(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        proxyServer?.stop(); proxyServer = nil
        plainPipes.values.forEach { $0.stop() }; plainPipes.removeAll()
        EngineProvider.shared.dataClient.stop()
        SharedConfig.sharedDefaults.set(false, forKey: SharedConfig.keyProxyStarted)
        completionHandler()
    }

    /// Новый TCP-поток приложения Яндекс Музыки.
    override func handleNewFlow(_ flow: NEFlow) -> Bool {
        guard let tcp = flow as? NEAppProxyTCPFlow else { return false }
        let host = hostString(tcp.remoteEndpoint)
        let port = portInt(tcp.remoteEndpoint)

        if let host = host, SharedConfig.interceptedHosts.contains(host), port == 443, let server = proxyServer {
            queue.async { self.handleMITM(flow: tcp, server: server) }
        } else {
            queue.async { self.handlePlain(flow: tcp, host: host ?? "", port: port) }
        }
        return true
    }

    // MARK: - MITM-поток: приложение ↔ локальный ProxyServer

    private func handleMITM(flow: NEAppProxyTCPFlow, server: ProxyServer) {
        let local = NWConnection(host: .init("127.0.0.1"), port: .init(integerLiteral: server.port), using: .tcp)
        local.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready: self.bridge(flow: flow, to: local)
            case .failed(let err):
                NSLog("[FC] MITM local conn failed: \(err)")
                flow.closeWriteWithError(nil)
            default: break
            }
        }
        local.start(queue: queue)
    }

    // MARK: - Plain-поток: приложение ↔ реальный адресат (без подмены)

    private func handlePlain(flow: NEAppProxyTCPFlow, host: String, port: Int) {
        let pipe = PlainPipe(flow: flow, host: host, port: port, queue: queue)
        plainPipes[ObjectIdentifier(pipe)] = pipe
        pipe.start()
    }

    // MARK: - Bridge:双向 flow ↔ NWConnection

    private func bridge(flow: NEAppProxyTCPFlow, to conn: NWConnection) {
        weak var weakConn: NWConnection? = conn
        let up: () -> Void = { [weak self] in
            guard let self = self else { return }
            flow.readData { data, error in
                if let data = data, !data.isEmpty {
                    weakConn?.send(content: data, completion: .contentProcessed { _ in up() })
                } else if data == nil {
                    // data == nil (EOF: клиент закрыл поток) либо error — half-close upstream
                    weakConn?.send(content: nil, completion: .contentProcessed { _ in })
                } else { up() }
            }
        }
        let down: () -> Void = { [weak self] in
            guard let self = self else { return }
            conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, _, err in
                if let data = data, !data.isEmpty {
                    flow.write(data, withCompletionHandler: { err in if err == nil { down() } })
                } else if err != nil { flow.closeWriteWithError(nil) }
                else { down() }
            }
        }
        up(); down()
    }

    // MARK: - Извлечение host/port из NWEndpoint

    private func hostString(_ endpoint: NWEndpoint) -> String? {
        if case .hostPort(let host, _) = endpoint {
            if case .name(let name, _) = host { return name }
            if case .ipv4(let addr) = host { return "\(addr)" }
            if case .ipv6(let addr) = host { return "\(addr)" }
        }
        return nil
    }
    private func portInt(_ endpoint: NWEndpoint) -> Int {
        if case .hostPort(_, let port) = endpoint, case .port(let p) = port { return Int(p.rawValue) }
        return 0
    }
}

// MARK: - PlainPipe: прямой pipe для не-Yandex трафика

final class PlainPipe {
    private let flow: NEAppProxyTCPFlow
    private let host: String
    private let port: Int
    private let queue: DispatchQueue
    private var conn: NWConnection?

    init(flow: NEAppProxyTCPFlow, host: String, port: Int, queue: DispatchQueue) {
        self.flow = flow; self.host = host; self.port = port; self.queue = queue
    }

    func start() {
        guard port > 0 else { flow.closeWriteWithError(nil); return }
        let conn = NWConnection(host: .init(host), port: .init(integerLiteral: UInt16(port)), using: .tcp)
        self.conn = conn
        conn.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            if case .ready = state { self.pump() }
            if case .failed = state { self.flow.closeWriteWithError(nil) }
        }
        conn.start(queue: queue)
    }

    private func pump() {
        guard let conn = conn else { return }
        let up: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.flow.readData { data, error in
                if let data = data, !data.isEmpty {
                    conn.send(content: data, completion: .contentProcessed { _ in up() })
                } else {
                    // data == nil (EOF: клиент закрыл поток), либо error, либо пустой буфер —
                    // закрываем запись в upstream (send nil = half-close).
                    conn.send(content: nil, completion: .contentProcessed { _ in })
                }
            }
        }
        let down: () -> Void = { [weak self] in
            guard let self = self else { return }
            conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, _, err in
                if let data = data, !data.isEmpty {
                    self.flow.write(data, withCompletionHandler: { _ in down() })
                } else if err != nil { self.flow.closeWriteWithError(nil) }
                else { down() }
            }
        }
        up(); down()
    }

    func stop() { conn?.cancel(); conn = nil }
}
