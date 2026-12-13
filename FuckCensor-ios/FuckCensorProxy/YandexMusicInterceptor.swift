//  YandexMusicInterceptor.swift
//  FuckCensorProxy — маршрутизация запросов и применение подмены.
//
//  Главный «мозг» прокси: для каждого HTTP-запроса от приложения Яндекс Музыки решает,
//  что с ним делать:
//    .respondLocally  — ответить сам, не ходя в upstream (тексты песен, кэш аудио);
//    .forwardThen     — пробросить к реальному api.music.yandex.net:443 и применить
//                       к ответу подмену (file-info → AudioSubstitutor, метаданные →
//                       MetadataSubstitutor, прочее — passthrough).
//
//  Это разделение логики подмены (в FuckCensorCore) и HTTP-роутинга (в прокси).

import Foundation

enum InterceptPlan {
    /// Ответить сами, не ходя в сеть.
    case respondLocally(HTTPResponse)
    /// Пробросить к upstream и применить transform к ответу.
    case forwardThen(transform: (HTTPResponse) -> HTTPResponse)
}

final class YandexMusicInterceptor {
    static let shared = YandexMusicInterceptor()

    private let engine = EngineProvider.shared.engine
    private let audio = AudioSubstitutor.shared
    private let meta = MetadataSubstitutor.shared
    private(set) var localServeBase: String = ""   // http://127.0.0.1:<port> — ставит ProxyServer

    private init() {}

    func setLocalServeBase(_ base: String) { localServeBase = base }

    // MARK: - План обработки запроса

    func plan(for req: HTTPRequest) -> InterceptPlan {
        let path = req.path

        // 1. Раздача локального аудио-кэша: GET /audio/<key>.
        //    ProxyServer перезаписывает urls в downloadInfo на localServeBase/audio/<key>,
        //    когда аудио уже скачано. Здесь отдаём файл.
        if path.hasPrefix("/audio/") {
            return .respondLocally(serveCachedAudio(path: path))
        }

        // 2. Тексты песен из базы — отвечаем сами (inject.js lyricsResponse).
        if MetadataSubstitutor.isLyricsPath(path),
           let (tid, fmt) = MetadataSubstitutor.parseLyrics(path: path),
           engine.lyricsOf(tid) != nil {
            if let data = meta.lyricsResponse(trackId: tid, format: fmt,
                                              fetchText: { meta.fetchLyricsTextSync(url: $0) }) {
                return .respondLocally(HTTPResponse(status: 200,
                                                    headers: ["Content-Type": "application/json",
                                                              "Content-Length": String(data.count)],
                                                    body: data))
            }
            // не вышло (текст не скачался) — падаем к upstream
        }

        // 3. Проброс к upstream с подменой ответа.
        return .forwardThen(transform: { [weak self] resp in
            self?.applySubstitution(req: req, resp: resp) ?? resp
        })
    }

    // MARK: - Подмена ответа (для .forwardThen)

    private func applySubstitution(req: HTTPRequest, resp: HTTPResponse) -> HTTPResponse {
        guard engine.enabled, !resp.body.isEmpty else { return resp }
        var resp = resp
        let path = req.path
        let ct = resp.header("content-type") ?? ""

        // file-info → подмена аудио (AudioSubstitutor), с локальным URL кэша.
        if AudioSubstitutor.isFileInfoPath(path) {
            let ids = trackIdsFromRequest(req)
            let single = ids.count == 1 ? ids.first : nil
            if let newBody = audio.substitute(body: resp.body, requestedTrackId: single,
                                              requestedTrackIds: ids, localServeURL: localServeBase) {
                resp.body = newBody
                resp.setHeader("content-length", String(newBody.count))
                noteReplaced(ids: ids)
            }
            return resp
        }

        // Метаданные JSON → MetadataSubstitutor.
        if MetadataSubstitutor.shouldProcess(path: path, contentType: ct) {
            let url = "https://" + (req.header("host") ?? "api.music.yandex.net") + path
            if let newBody = meta.substitute(url: url, body: resp.body) {
                resp.body = newBody
                resp.setHeader("content-length", String(newBody.count))
            }
        }
        return resp
    }

    // MARK: - Раздача кэша аудио

    private func serveCachedAudio(path: String) -> HTTPResponse {
        let key = String(path.dropFirst("/audio/".count)).split(separator: "?").first.map(String.init) ?? ""
        let file = AudioCache.shared.fileURL(forCacheKey: key)
        guard let file = file, let data = try? Data(contentsOf: file) else {
            return HTTPResponse(status: 404, headers: ["Content-Type": "text/plain", "Content-Length": "9"],
                                body: Data("not found".utf8))
        }
        let ext = (file.path as NSString).pathExtension.lowercased()
        let mime = ["mp3": "audio/mpeg", "m4a": "audio/mp4", "mp4": "audio/mp4",
                    "aac": "audio/aac", "ogg": "audio/ogg"][ext] ?? "audio/mpeg"
        return HTTPResponse(status: 200,
                            headers: ["Content-Type": mime, "Content-Length": String(data.count),
                                      "Cache-Control": "max-age=86400"],
                            body: data)
    }

    // MARK: - Вспомогательное

    /// trackId из тела file-info запроса: {trackId} или {trackIds:[...]} или ?track-ids=.
    private func trackIdsFromRequest(_ req: HTTPRequest) -> [String] {
        if let q = URL(string: "https://x" + req.path)?.queryParam("track-id") { return [q] }
        if let qids = URL(string: "https://x" + req.path)?.queryParam("track-ids") {
            return qids.split(separator: ",").map(String.init)
        }
        guard let json = try? JSONSerialization.jsonObject(with: req.body, options: []) as? [String: Any] else { return [] }
        if let id = json["trackId"] { return [String(describing: id)] }
        if let ids = json["trackIds"] as? [Any] { return ids.map { String(describing: $0) } }
        return []
    }

    /// Записать событие замены в историю (порт window.__fkcEvents / noteReplaced).
    private func noteReplaced(ids: [String]) {
        for id in ids {
            guard let url = engine.replacementUrl(for: id) else { continue }
            HistoryStore.append(ReplacementEvent(trackId: id, url: url, title: "", artist: "", cover: ""))
        }
        let count = SharedConfig.sharedDefaults.integer(forKey: SharedConfig.keyReplacedCount) + ids.count
        SharedConfig.sharedDefaults.set(count, forKey: SharedConfig.keyReplacedCount)
    }
}

private extension URL {
    func queryParam(_ key: String) -> String? {
        URLComponents(url: self, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == key })?.value
    }
}
