//  VPNManager.swift
//  FuckCensor (контейнер-приложение) — конфигурация и запуск Network Extension.
//
//  ⚠️ providerBundleID — замени на свой bundle id расширения (см. README, шаг 2).

import Foundation
import Combine
import NetworkExtension
import ActivityKit

final class VPNManager: ObservableObject {
    @Published var status: NEVPNStatus = .invalid
    @Published var configError: String?
    @Published var isInstalled = false

    /// Bundle id таргета FuckCensorProxy. ⚠️ ПОЛЬЗОВАТЕЛЬ: замени `yourname` (см. README).
    static let providerBundleID = "ru.yourname.fuckcensor.proxy"

    private var manager: NETunnelProviderManager?

    init() { reload() }

    func reload() {
        NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, _ in
            let m = managers?.first ?? NETunnelProviderManager()
            self?.manager = m
            m.connection.statusUpdateHandler = { [weak self] s in
                DispatchQueue.main.async {
                    self?.status = s
                    self?.syncLiveActivity(status: s)
                }
            }
            DispatchQueue.main.async {
                self?.status = m.connection.status
                self?.isInstalled = m.protocolConfiguration != nil
                self?.syncLiveActivity(status: m.connection.status)
            }
        }
    }

    /// Создать/обновить конфигурацию туннеля. Захватываем весь трафик, провайдер фильтрует
    /// внутри (MITM только api.music.yandex.net:443, остальное — plain pipe). На sideload
    /// без MDM это надёжнее per-app rules.
    func install(completion: @escaping (Bool) -> Void) {
        NETunnelProviderManager.loadAllFromPreferences { [weak self] managers, _ in
            let m = managers?.first ?? NETunnelProviderManager()
            let proto = NETunnelProviderProtocol()
            proto.providerBundleIdentifier = VPNManager.providerBundleID
            proto.serverAddress = "FuckCensor"
            proto.disconnectOnSleep = false
            proto.includeAllNetworks = false
            proto.excludeLocalNetworks = true
            m.protocolConfiguration = proto
            m.localizedDescription = "FuckCensor"
            m.isEnabled = true
            m.saveToPreferences { [weak self] err in
                DispatchQueue.main.async {
                    if let err = err { self?.configError = err.localizedDescription; completion(false) }
                    else { self?.manager = m; self?.isInstalled = true; completion(true) }
                }
            }
        }
    }

    func start() {
        guard let m = manager, m.protocolConfiguration != nil else {
            install { [weak self] ok in if ok { self?.start() } }; return
        }
        do { try m.connection.startVPNTunnel() } catch { configError = error.localizedDescription }
    }

    func stop() { manager?.connection.stopVPNTunnel() }

    func toggle() {
        switch status {
        case .connected, .connecting, .reasserting: stop()
        default: start()
        }
    }

    /// Deep-link handler: fc://toggle — переключить туннель (fallback виджета на iOS 16).
    /// Также поддерживает fc://on и fc://off для явного включения/выключения.
    func handle(url: URL) {
        guard url.scheme?.lowercased() == "fc" else { return }
        switch url.host?.lowercased() {
        case "toggle": toggle()
        case "on": start()
        case "off": stop()
        default: break
        }
    }

    // MARK: - Live Activity (Dynamic Island, iOS 16.1+)

    /// Запустить/завершить Live Activity по статусу туннеля.
    func syncLiveActivity(status: NEVPNStatus) {
        guard #available(iOS 16.1, *) else { return }
        switch status {
        case .connected: startLiveActivity()
        case .disconnected, .invalid: endLiveActivity()
        default: break
        }
    }

    /// Обновить счётчик замен в активной Live Activity (вызывать после model.refresh()).
    func updateLiveActivity() {
        guard #available(iOS 16.1, *), status == .connected else { return }
        let count = SharedConfig.sharedDefaults.integer(forKey: SharedConfig.keyReplacedCount)
        Task {
            let state = FCActivityAttributes.ContentState(connected: true, replacedCount: count)
            for a in Activity<FCActivityAttributes>.activities { await a.update(using: state) }
        }
    }

    @available(iOS 16.1, *)
    private func startLiveActivity() {
        Task {
            let count = SharedConfig.sharedDefaults.integer(forKey: SharedConfig.keyReplacedCount)
            let state = FCActivityAttributes.ContentState(connected: true, replacedCount: count)
            if let existing = Activity<FCActivityAttributes>.activities.first {
                await existing.update(using: state)
            } else {
                do {
                    _ = try Activity.request(attributes: FCActivityAttributes(), contentState: state, pushType: nil)
                } catch { NSLog("[FC] LiveActivity start: \(error.localizedDescription)") }
            }
        }
    }

    @available(iOS 16.1, *)
    private func endLiveActivity() {
        Task {
            for a in Activity<FCActivityAttributes>.activities { await a.end(nil, dismissalPolicy: .immediate) }
        }
    }
}
