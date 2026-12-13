//  AudioCache.swift
//  FuckCensorCore — локальное кэширование аудио-замен.
//
//  Заменённое аудио лежит в базе FkCensorData на GitHub/storage. Чтобы повторное
//  воспроизведение не качало файл заново и работало офлайн, прокси кэширует его
//  в общем App Group-контейнере и раздаёт через локальный эндпоинт
//  http://127.0.0.1:<port>/audio/<hash> (см. ProxyServer + AudioSubstitutor).
//
//  Кэш ключится хэшем URL (не самим URL — он длинный и с query-параметром версии):
//  так файл версии v=1 и v=2 лежат рядом, а bump версии даёт новый файловый путь.

import Foundation
import CryptoKit

public final class AudioCache {
    public static let shared = AudioCache()

    private let dir: URL
    private let session: URLSession
    private var inFlight: [String: URLSessionDownloadTask] = [:]
    private let queue = DispatchQueue(label: "fc.audio.cache")
    private var sizeBytes: Int64 = 0
    private let maxBytes: Int64 = 512 * 1024 * 1024   // 512 МБ

    private init() {
        dir = SharedConfig.containerURL.appendingPathComponent("audiocache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.httpMaximumConnectionsPerHost = 4
        session = URLSession(configuration: cfg)
        recomputeSize()
    }

    /// Хэш URL → имя файла в кэше. Расширение берём из URL (.mp3/.m4a).
    public static func key(for url: String) -> String {
        let digest = SHA256.hash(data: Data(url.utf8)).compactMap { String(format: "%02x", $0) }.joined()
        let ext = (url as NSString).pathExtension.lowercased()
        let safeExt = ["mp3", "m4a", "mp4", "aac", "ogg"].contains(ext) ? ext : "mp3"
        return digest + "." + safeExt
    }

    public func fileURL(for url: String) -> URL? {
        let path = dir.appendingPathComponent(Self.key(for: url))
        return FileManager.default.fileExists(atPath: path.path) ? path : nil
    }

    /// Файл в кэше по готовому ключу (для раздачи ProxyServer-ом через /audio/<key>).
    public func fileURL(forCacheKey key: String) -> URL? {
        let path = dir.appendingPathComponent(key)
        return FileManager.default.fileExists(atPath: path.path) ? path : nil
    }

    public func isCached(_ url: String) -> Bool { fileURL(for: url) != nil }

    /// Скачать и сохранить в кэш (если ещё нет). Потокобезопасно: параллельные запросы
    /// одного URL не дублируются.
    public func fetch(_ url: String, completion: @escaping (Bool) -> Void) {
        if isCached(url) { completion(true); return }
        guard let u = URL(string: url) else { completion(false); return }
        let key = Self.key(for: url)
        queue.sync {
            if inFlight[key] != nil { completion(false); return }   // уже качается
        }
        let task = session.downloadTask(with: u) { [weak self] tempURL, _, _ in
            guard let self = self, let temp = tempURL else { completion(false); return }
            let dest = self.dir.appendingPathComponent(key)
            do {
                if FileManager.default.fileExists(atPath: dest.path) {
                    try? FileManager.default.removeItem(at: dest)
                }
                try FileManager.default.moveItem(at: temp, to: dest)
                self.queue.sync {
                    self.inFlight[key] = nil
                    if let sz = try? FileManager.default.attributesOfItem(atPath: dest.path)[.size] as? Int64 {
                        self.sizeBytes += sz
                    }
                    self.evictIfNeeded()
                }
                completion(true)
            } catch {
                completion(false)
            }
        }
        queue.sync { inFlight[key] = task }
        task.resume()
    }

    /// Предзагрузка списка треков очереди — аналог preloaded в inject.js (строки 4097–4102).
    public func preload(urls: [String]) {
        for u in urls.prefix(20) { fetch(u) { _ in } }
    }

    public func clear() {
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        queue.sync { sizeBytes = 0 }
    }

    public func currentSizeBytes() -> Int64 { queue.sync { sizeBytes } }

    // MARK: - LRU-вытеснение

    private func recomputeSize() {
        var total: Int64 = 0
        if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey]) {
            for f in files {
                if let v = try? f.resourceValues(forKeys: [.fileSizeKey]), let s = v.fileSize { total += Int64(s) }
            }
        }
        sizeBytes = total
    }

    private func evictIfNeeded() {
        guard sizeBytes > maxBytes else { return }
        // удаляем самые старые по mtime, пока не уложимся
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])
            .sorted(by: { (a, b) -> Bool in
                let ta = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let tb = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return ta < tb
            }) else { return }
        for f in files {
            if sizeBytes <= maxBytes { break }
            let sz = (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            try? FileManager.default.removeItem(at: f)
            sizeBytes -= Int64(sz)
        }
    }
}
