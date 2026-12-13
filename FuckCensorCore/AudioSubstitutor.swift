//  AudioSubstitutor.swift
//  FuckCensorCore — подмена аудио в ответах file-info (порт хука file-info из inject.js,
//  строки 4057–4273).
//
//  Это слой-обёртка над SubstitutionEngine для маршрута file-info:
//    - подменяет downloadInfo/fileInfo на URL аудио без цензуры;
//    - параллельно предзагружает замену в AudioCache (повторное воспроизведение — из кэша);
//    - если аудио уже в кэше, отдаёт локальный URL, который ProxyServer раздаёт через
//      http://127.0.0.1:<port>/audio/<hash>.
//
//  На десктопе этот хук был внутри процесса клиента (патч get-file-info). На iOS прокси
//  перехватывает HTTP-ответ file-info и применяет ту же подмену.

import Foundation

public final class AudioSubstitutor {
    public static let shared = AudioSubstitutor()

    private let engine: SubstitutionEngine
    private init() { engine = EngineProvider.shared.engine }

    /// Признак, что путь — это запрос file-info (single или batch).
    /// Маршруты: get-file-info, resources/v2/file-info (+ batch-варианты). Порт inject.js.
    public static func isFileInfoPath(_ path: String) -> Bool {
        return path.contains("/get-file-info") || path.contains("/resources/v2/file-info")
            || path.contains("/file-info")
    }

    /// Подменить ответ file-info. Возвращает новый body или nil (не трогаем).
    /// localServeURL — база локального эндпоинта прокси (http://127.0.0.1:<port>); если
    /// аудио уже в кэше, URL в downloadInfo переписывается на локальный.
    public func substitute(body: Data, requestedTrackId: String?, requestedTrackIds: [String],
                           localServeURL: String?) -> Data? {
        guard engine.enabled else { return nil }
        guard let newBody = engine.substituteFileInfo(body: body,
                                                      requestedTrackId: requestedTrackId,
                                                      requestedTrackIds: requestedTrackIds) else { return nil }

        // Предзагрузка в кэш + опциональная переписка URL на локальный.
        var rewritten = newBody
        if let local = localServeURL {
            rewritten = rewriteToLocal(body: rewritten, ids: requestedTrackId.map { [$0] } ?? requestedTrackIds, base: local)
        }
        // fire-and-forget предзагрузка
        for id in (requestedTrackId.map { [$0] } ?? requestedTrackIds) {
            if let url = engine.replacementUrl(for: id) {
                AudioCache.shared.fetch(url) { _ in }
            }
        }
        return rewritten
    }

    /// Переписать urls/url в downloadInfo на локальный URL кэша, если файл уже скачан.
    private func rewriteToLocal(body: Data, ids: [String], base: String) -> Data {
        guard let json = try? JSONSerialization.jsonObject(with: body, options: [.mutableContainers]) as? NSMutableDictionary else { return body }
        let singleFields = ["fileInfo", "downloadInfo"]
        let batchFields = ["fileInfos", "downloadInfos"]
        var changed = false

        for field in singleFields {
            if let di = json[field] as? NSMutableDictionary {
                if let tid = di["trackId"] as? String, let url = engine.replacementUrl(for: tid),
                   let local = localURL(for: url, base: base) {
                    di["url"] = local; di["urls"] = NSMutableArray(array: [local]); changed = true
                }
            }
        }
        for field in batchFields {
            if let list = json[field] as? NSMutableArray {
                for i in 0..<list.count {
                    if let di = list[i] as? NSMutableDictionary, let tid = di["trackId"] as? String,
                       let url = engine.replacementUrl(for: tid), let local = localURL(for: url, base: base) {
                        di["url"] = local; di["urls"] = NSMutableArray(array: [local]); changed = true
                    }
                }
            }
        }
        return changed ? (try? JSONSerialization.data(withJSONObject: json, options: [])) ?? body : body
    }

    private func localURL(for replacementURL: String, base: String) -> String? {
        guard AudioCache.shared.isCached(replacementURL) else { return nil }
        let key = AudioCache.key(for: replacementURL)
        return base + "/audio/" + key
    }
}
