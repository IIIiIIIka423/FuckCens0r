//  FuckCensorApp.swift
//  FuckCensor (контейнер-приложение) — точка входа.

import SwiftUI

@main
struct FuckCensorApp: App {
    @StateObject private var vpn = VPNManager()
    @StateObject private var data = DataStoreManager()
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // CA: openssl-сертификаты в bundle (из generate-ca.sh) — основа. Если их нет
        // (скрипт не запускали) — fallback на runtime-генерацию RootCA.
        do { try RootCA.shared.ensureGenerated() }
        catch { NSLog("[FC] RootCA fallback: \(error.localizedDescription)") }
        // Подгружаем кэш базы и запускаем синхронизацию (кэш уже в EngineProvider.shared).
        EngineProvider.shared.dataClient.start()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(vpn)
                .environmentObject(data)
                .environmentObject(model)
                .onAppear {
                    data.checkAppGroup()
                    model.refresh()
                }
                // Deep-link fc://toggle — fallback виджета на iOS 16 (и при необходимости
                // на iOS 17, если система не разрешит startVPNTunnel из процесса виджета).
                .onOpenURL { url in vpn.handle(url: url) }
                // Обновляем статус при возврате из фона (виджет мог переключить туннель).
                .onChange(of: scenePhase) { phase in
                    if phase == .active { vpn.reload(); model.refresh(); vpn.updateLiveActivity() }
                }
        }
    }
}

/// Состояние UI: статус базы, диагностика пиннинга, история замен, тумблер подмены.
final class AppModel: ObservableObject {
    @Published var enabled: Bool = EngineProvider.shared.engine.enabled
    @Published var lastSync: Date?
    @Published var reachable: Bool = false
    @Published var lastError: String?
    @Published var proxyStarted: Bool = false
    @Published var pinningBlocked: Bool = false
    @Published var lastMitmError: String?
    @Published var replacedCount: Int = 0
    @Published var history: [ReplacementEvent] = []
    @Published var caReady: Bool = false

    func refresh() {
        let d = SharedConfig.sharedDefaults
        enabled = d.bool(forKey: SharedConfig.keyEnabled)
        lastSync = d.object(forKey: SharedConfig.keyLastSync) as? Date
        reachable = d.bool(forKey: SharedConfig.keyReachable)
        lastError = d.string(forKey: SharedConfig.keyLastError)
        proxyStarted = d.bool(forKey: SharedConfig.keyProxyStarted)
        pinningBlocked = d.bool(forKey: SharedConfig.keyPinningBlocked)
        lastMitmError = d.string(forKey: SharedConfig.keyLastMitmError)
        replacedCount = d.integer(forKey: SharedConfig.keyReplacedCount)
        history = HistoryStore.load()
        caReady = CertAuthority.isReady
    }

    func setEnabled(_ on: Bool) { EngineProvider.shared.setEnabled(on); enabled = on }
    func clearHistory() { HistoryStore.clear(); history = [] }
}
