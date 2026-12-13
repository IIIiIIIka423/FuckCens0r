//  FkCensorDataClient.swift
//  FuckCensor — загрузка и кэш базы замен list_v2.json.
//
//  Порт логики синхронизации из inject.js (строки 8–16, SYNC_MS = 10 минут):
//  https://raw.githubusercontent.com/fcensor-data/FkCensorData/refs/heads/main/list_v2.json
//  Список кэшируется в общем App Group-контейнере, чтобы Network Extension читал его
//  без сети (GitHub бывает заблокирован — inject.js строки 23–25 про reachable).

import Foundation

public final class FkCensorDataClient {
    public static let listURL = URL(string: "https://raw.githubusercontent.com/fcensor-data/FkCensorData/refs/heads/main/list_v2.json")!
    public static let syncInterval: TimeInterval = 10 * 60   // SYNC_MS
    public static let recheckOnError: TimeInterval = 60      // RECHECK_MS

    private let engine: SubstitutionEngine
    private let cacheURL: URL
    private let session: URLSession
    private var timer: DispatchSourceTimer?
    public private(set) var lastSync: Date?
    public private(set) var lastError: String?
    public private(set) var reachable = true

    public init(engine: SubstitutionEngine, cacheURL: URL) {
        self.engine = engine
        self.cacheURL = cacheURL
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.httpAdditionalHeaders = ["User-Agent": "FuckCensor-iOS/1.0"]
        self.session = URLSession(configuration: cfg)
    }

    /// Запускает периодическую синхронизацию (каждые SYNC_MS, при ошибке — RECHECK_MS).
    public func start() {
        // Сначала из кэша — чтобы прокси работал сразу, до первого успешного запроса.
        loadFromCache()
        syncNow()
        scheduleNext(after: Self.syncInterval)
    }

    public func stop() {
        timer?.cancel()
        timer = nil
    }

    /// Одна попытка синхронизации. Сохраняет в кэш и обновляет движок.
    public func syncNow() {
        let task = session.dataTask(with: Self.listURL) { [weak self] data, _, error in
            guard let self = self else { return }
            if let error = error {
                self.lastError = error.localizedDescription
                self.reachable = false
                self.scheduleNext(after: Self.recheckOnError)
                return
            }
            guard let data = data, !data.isEmpty else {
                self.lastError = "пустой ответ"
                self.reachable = false
                self.scheduleNext(after: Self.recheckOnError)
                return
            }
            do {
                try self.engine.update(from: data)
                try self.saveToCache(data)
                self.lastSync = Date()
                self.lastError = nil
                self.reachable = true
                self.scheduleNext(after: Self.syncInterval)
            } catch {
                self.lastError = "разбор списка: \(error.localizedDescription)"
                self.reachable = true // данные дошли, просто не разобрались — не частим
                self.scheduleNext(after: Self.syncInterval)
            }
        }
        task.resume()
    }

    private func scheduleNext(after interval: TimeInterval) {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + interval)
        t.setEventHandler { [weak self] in self?.syncNow() }
        t.resume()
        timer = t
    }

    // MARK: - Кэш в общем контейнере

    private func loadFromCache() {
        guard let data = try? Data(contentsOf: cacheURL) else { return }
        try? engine.update(from: data)
    }
    private func saveToCache(_ data: Data) throws {
        let dir = cacheURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: cacheURL, options: .atomic)
    }

    /// Загрузка текста песни из базы (lyrics .lrc/.txt). inject.js lyricsText (строки 879–886).
    public func fetchLyricsText(url: String, completion: @escaping (String?) -> Void) {
        guard let u = URL(string: url) else { completion(nil); return }
        session.dataTask(with: u) { data, _, _ in
            completion(data.flatMap { String(data: $0, encoding: .utf8) })
        }.resume()
    }
}
