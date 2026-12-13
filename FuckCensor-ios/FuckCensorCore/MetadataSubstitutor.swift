//  MetadataSubstitutor.swift
//  FuckCensorCore — подмена метаданных в JSON-ответах api.music.yandex.net
//  (порт processApi / walk / applyTrack / applyAlbum / applyArtist из inject.js,
//  строки 568–814, 1903–1917) + тексты песен (строки 867–912).
//
//  Слой-обёртка над SubstitutionEngine для двух маршрутов:
//    - обычные JSON-ответы API → processApiResponse (подмена метаданных);
//    - tracks/{id}/lyrics → текст из базы как data:-URL.

import Foundation

public final class MetadataSubstitutor {
    public static let shared = MetadataSubstitutor()

    private let engine: SubstitutionEngine
    private init() { engine = EngineProvider.shared.engine }

    /// Является ли путь запросом текстов песен: tracks/{id}/lyrics.
    public static func isLyricsPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        return parts.count >= 3 && parts[0] == "tracks" && parts[2].hasPrefix("lyrics")
    }

    /// Вытащить (trackId, format) из пути tracks/{id}/lyrics?format=TEXT|LRC.
    public static func parseLyrics(path: String) -> (String, String)? {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 3, parts[0] == "tracks" else { return nil }
        let fmt = URL(string: "https://x/" + path)?.queryParam("format") ?? "TEXT"
        return (parts[1], fmt)
    }

    /// Подменить JSON-ответ API. Возвращает новый body или nil (не трогаем).
    public func substitute(url: String, body: Data) -> Data? {
        engine.processApiResponse(url: url, body: body)
    }

    /// Решить, надо ли применять подмену метаданных к ответу с этим content-type/путём.
    public static func shouldProcess(path: String, contentType: String) -> Bool {
        let ct = contentType.lowercased()
        if ct.contains("json") { return true }
        // Yandex API отдаёт JSON даже без явного content-type для этих маршрутов
        let prefixes = ["/tracks", "/albums", "/artists", "/users", "/feed", "/landings", "/search",
                        "/playlists", "/collection", "/quotas", "/dislikes"]
        return prefixes.contains(where: { path.hasPrefix($0) })
    }

    /// Собрать ответ на lyrics из базы (не ходим в upstream). Порт lyricsResponse.
    public func lyricsResponse(trackId: String, format: String,
                               fetchText: (String) -> String?) -> Data? {
        guard let body = engine.buildLyricsResponse(trackId: trackId, format: format, fetchText: fetchText) else { return nil }
        let wrapped: [String: Any] = ["invocationInfo": [:], "result": body]
        return try? JSONSerialization.data(withJSONObject: wrapped, options: [])
    }

    /// Загрузить текст песни синхронно (для прокси: блокирующий запрос к GitHub).
    public func fetchLyricsTextSync(url: String) -> String? {
        guard let u = URL(string: url) else { return nil }
        let sem = DispatchSemaphore(value: 0)
        var result: String?
        URLSession.shared.dataTask(with: u) { data, _, _ in
            result = data.flatMap { String(data: $0, encoding: .utf8) }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 8)
        return result
    }
}

private extension URL {
    func queryParam(_ key: String) -> String? {
        URLComponents(url: self, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == key })?.value
    }
}
