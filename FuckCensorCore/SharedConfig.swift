//  SharedConfig.swift
//  FuckCensor — общая конфигурация и состояние между приложением и Network Extension.
//
//  Контейнер-приложение и Network Extension — это два разных процесса в iOS. Они обмениваются
//  состоянием через общий App Group (файловый контейнер + UserDefaults) и через конфигурацию
//  туннеля (NETunnelProviderManager). Здесь — централизованный доступ к этому общему хранилищу.

import Foundation

public enum SharedConfig {
    /// ⚠️ ПОЛЬЗОВАТЕЛЬ: замени `yourname` на свой ник (один sed по всему проекту, см. README).
    /// App Group ID = group.<bundle-app>. Должен совпадать в обоих таргетах.
    public static let appGroupID = "group.ru.yourname.fuckcensor"

    /// Bundle ID приложения Яндекс Музыки на iOS — перехватываем только его (per-app VPN).
    public static let yandexMusicBundleID = "ru.yandex.mobile.music"

    /// Хосты, чьи HTTPS-ответы подменяем. Только api.music.yandex.net (метаданные + file-info).
    /// Аудиофайлы со storage.mds.yandex.net подменять на уровне сети не нужно: мы подменяем
    /// URL в downloadInfo, и клиент сам идёт за нашим файлом на GitHub/CDN базы замен.
    public static let interceptedHosts: Set<String> = ["api.music.yandex.net"]

    public static var containerURL: URL {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
            ?? FileManager.default.temporaryDirectory
    }

    public static var sharedDefaults: UserDefaults {
        UserDefaults(suiteName: appGroupID) ?? .standard
    }

    // Кэш базы замен и состояние — файлы в общем контейнере
    public static var listCacheURL: URL { containerURL.appendingPathComponent("list_v2.json") }
    public static var historyURL: URL { containerURL.appendingPathComponent("history.json") }

    // Ключи в sharedDefaults
    public static let keyEnabled = "fc.enabled"
    public static let keyLastSync = "fc.lastSync"
    public static let keyReachable = "fc.reachable"
    public static let keyLastError = "fc.lastError"
    public static let keyProxyStarted = "fc.proxyStarted"
    public static let keyPinningBlocked = "fc.pinningBlocked"      // диагностика cert-pinning
    public static let keyReplacedCount = "fc.replacedCount"
    public static let keyLastMitmError = "fc.lastMitmError"
}

// MARK: - Общий движок (один экземпляр на процесс)

/// Доступ к единственному SubstitutionEngine + клиенту базы в каждом процессе.
/// В контейнер-приложении и в Network Extension — свой экземпляр, но состояние базы
/// они читают из одного кэша (SharedConfig.listCacheURL), поэтому согласованы.
public final class EngineProvider {
    public static let shared = EngineProvider()

    public let engine = SubstitutionEngine()
    public lazy var dataClient = FkCensorDataClient(engine: engine, cacheURL: SharedConfig.listCacheURL)

    private init() {
        engine.enabled = SharedConfig.sharedDefaults.bool(forKey: SharedConfig.keyEnabled)
        // По умолчанию включено — пользователь тумблером выключает, если надо
        if SharedConfig.sharedDefaults.object(forKey: SharedConfig.keyEnabled) == nil {
            engine.enabled = true
            SharedConfig.sharedDefaults.set(true, forKey: SharedConfig.keyEnabled)
        }
        // При старте процесса — загрузить кэш базы, чтобы прокси работал сразу
        if let data = try? Data(contentsOf: SharedConfig.listCacheURL) {
            try? engine.update(from: data)
        }
    }

    public func setEnabled(_ on: Bool) {
        engine.enabled = on
        SharedConfig.sharedDefaults.set(on, forKey: SharedConfig.keyEnabled)
    }
}

// MARK: - История замен (порт window.__fkcEvents, inject.js строки 472–490)

public struct ReplacementEvent: Codable {
    public let trackId: String
    public let url: String
    public let title: String
    public let artist: String
    public let cover: String
    public let at: Date

    public init(trackId: String, url: String, title: String, artist: String, cover: String, at: Date = Date()) {
        self.trackId = trackId; self.url = url; self.title = title
        self.artist = artist; self.cover = cover; self.at = at
    }
}

public enum HistoryStore {
    private static let max = 200

    public static func append(_ event: ReplacementEvent) {
        var items = load()
        items.insert(event, at: 0)
        if items.count > max { items = Array(items.prefix(max)) }
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: SharedConfig.historyURL, options: .atomic)
        }
    }
    public static func load() -> [ReplacementEvent] {
        guard let data = try? Data(contentsOf: SharedConfig.historyURL) else { return [] }
        return (try? JSONDecoder().decode([ReplacementEvent].self, from: data)) ?? []
    }
    public static func clear() { try? FileManager.default.removeItem(at: SharedConfig.historyURL) }
}
