//  FCTunnelController.swift
//  FuckCensorWidget — общий контроллер туннеля для виджета.
//
//  Работает с тем же сохранённым NETunnelProviderManager, что и VPNManager контейнера:
//  loadAllFromPreferences возвращает один и тот же persisted-конфиг в обоих процессах
//  (один team + один App Group), поэтому переключение из виджета и из приложения согласовано.
//
//  ⚠️ Требует entitlement com.apple.developer.networking.networkextension
//  (packet-tunnel-provider) в таргете виджета — см. Widget.entitlements.
//  Если система не разрешит startVPNTunnel из процесса виджета, виджет открывает
//  приложение по deep-link fc://toggle (fallback для iOS 16 и ниже).

import Foundation
import NetworkExtension

final class FCTunnelController {
    static let shared = FCTunnelController()

    /// ⚠️ ПОЛЬЗОВАТЕЛЬ: замени yourname (один sed по проекту, см. README).
    static let providerBundleID = "ru.yourname.fuckcensor.proxy"

    /// App Group — тот же, что у контейнера и прокси (для чтения счётчика замен).
    static let appGroupID = "group.ru.yourname.fuckcensor"

    private init() {}

    private var sharedDefaults: UserDefaults {
        UserDefaults(suiteName: Self.appGroupID) ?? .standard
    }

    // MARK: - Чтение состояния

    /// Текущий статус туннеля — для отрисовки виджета.
    func currentStatus() async -> NEVPNStatus {
        guard let m = await loadManager() else { return .invalid }
        return m.connection.status
    }

    func isInstalled() async -> Bool {
        await loadManager()?.protocolConfiguration != nil
    }

    var replacedCount: Int { sharedDefaults.integer(forKey: "fc.replacedCount") }

    /// Последние замены для среднего виджета — из history.json в App Group-контейнере
    /// (тот же файл, что пишет HistoryStore в контейнере/прокси).
    func historyPreview(_ limit: Int = 3) -> [FCHistoryItem] {
        guard let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupID),
              let data = try? Data(contentsOf: base.appendingPathComponent("history.json")),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return arr.prefix(limit).map { d in
            FCHistoryItem(trackId: d["trackId"] as? String ?? "",
                          title: d["title"] as? String ?? "",
                          artist: d["artist"] as? String ?? "")
        }
    }

    // MARK: - Переключение

    /// Переключить вкл/выкл. Возвращает новый статус.
    @discardableResult
    func toggle() async -> NEVPNStatus {
        guard let m = await loadManager() else {
            await install()
            return await start()
        }
        switch m.connection.status {
        case .connected, .connecting, .reasserting:
            m.connection.stopVPNTunnel()
            return .disconnected
        default:
            return await start()
        }
    }

    @discardableResult
    func start() async -> NEVPNStatus {
        guard let m = await loadManager(), m.protocolConfiguration != nil else { return .invalid }
        do { try m.connection.startVPNTunnel() } catch { NSLog("[FC widget] start: \(error.localizedDescription)") }
        return .connecting
    }

    func stop() async {
        await loadManager()?.connection.stopVPNTunnel()
    }

    func install() async {
        let m = await loadManager() ?? NETunnelProviderManager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = FCTunnelController.providerBundleID
        proto.serverAddress = "FuckCensor"
        proto.disconnectOnSleep = false
        proto.includeAllNetworks = false
        proto.excludeLocalNetworks = true
        m.protocolConfiguration = proto
        m.localizedDescription = "FuckCensor"
        m.isEnabled = true
        try? await saveManager(m)
    }

    // MARK: - NETunnelProviderManager (callback → async)

    private func loadManager() async -> NETunnelProviderManager? {
        await withCheckedContinuation { cont in
            NETunnelProviderManager.loadAllFromPreferences { managers, _ in
                cont.resume(returning: managers?.first)
            }
        }
    }

    private func saveManager(_ m: NETunnelProviderManager) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            m.saveToPreferences { _ in cont.resume() }
        }
    }
}

/// Элемент истории замен для среднего виджета (trackId + title + artist).
struct FCHistoryItem: Hashable {
    let trackId: String
    let title: String
    let artist: String
}
