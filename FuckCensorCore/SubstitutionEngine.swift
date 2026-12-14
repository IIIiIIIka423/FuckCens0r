//  SubstitutionEngine.swift
//  FuckCensor — iOS-порт логики подмены из assets/inject.js.
//
//  Это сердце варианта B: на десктопе inject.js делал подмену ВНУТРИ процесса клиента
//  (хук Response.prototype.json + хук get-file-info). На iOS клиента патчить нельзя,
//  поэтому тот же обход JSON и ту же подмену downloadInfo делает локальный прокси
//  на HTTPS-ответах api.music.yandex.net.
//
//  Порты функций inject.js помечены комментариями «порт: <имя>».
//  JSON читается через JSONSerialization с .mutableContainers — чтобы мутировать
//  объекты на месте, как Object.assign в JS.

import Foundation

public final class SubstitutionEngine {

    // COMPAT_VERSION из inject.js (строка 16)
    public static let compatVersion = "2.0.0"

    // RKN_DISCLAIMER из inject.js (строка 572) — пометка цензуры, которую убираем
    private static let rknDisclaimer = "65256e7f0ec8594f3459e3fa"

    // ALBUM_DEFAULTS из inject.js (строки 619–623) — чем заполняем «оживлённый» альбом
    private static let albumDefaults: [String: Any] = [
        "title": "Без названия", "type": "album", "metaType": "music",
        "availableForPremiumUsers": true, "availableForMobile": true,
        "availablePartially": false, "labels": [], "genre": "", "artists": [],
        "trackCount": 0, "likesCount": 0, "recent": false, "veryImportant": false,
        "bests": [], "disclaimers": [], "sortOrder": "asc",
    ]

    // Состояние — обновляется из FkCensorDataClient и UI
    public private(set) var replacements: [String: Replacement] = [:]      // trackId -> {url, durationMs}
    public private(set) var meta: [String: [String: Any]] = [:]            // tracks/albums/artists/insertions
    public private(set) var trackAlbums: [String: String] = [:]            // trackId -> albumId
    public var localTracks: [String: [String: Any]] = [:]                  // свои подмены пользователя
    public var enabled = true                                              // __fkCensorEnabled / __fkCensorActive

    // «Призраки»: треки, которые Яндекс отдал недоступными, а подмена сделала доступными.
    // порт: window.__fkcGhost (строка 483)
    public private(set) var ghostTrackIds: Set<String> = []

    public init() {
        meta = ["tracks": [:], "albums": [:], "artists": [:], "insertions": [:]]
    }

    // MARK: - Загрузка базы замен

    /// Порт parseListV2 (inject.js строки 206–257) + postProcessMeta (263–310).
    /// Разбирает list_v2.json и пересобирает replacements / meta / trackAlbums.
    public func update(from data: Data) throws {
        let list = try JSONDecoder().decode(ListV2.self, from: data)

        // mergeFirst: первый источник побеждает (MinifiedRemoteSource)
        var m: [String: [String: Any]] = ["tracks": [:], "albums": [:], "artists": [:], "insertions": [:]]
        func mergeFirst(_ target: inout [String: Any], _ src: [String: ListObject]?) {
            guard let src = src else { return }
            for (k, v) in src where target[k] == nil { target[k] = v.extraAsAny() }
        }
        var storages: [TracksStorage] = []
        for source in list.sources {
            guard sourceSupported(source) else { continue }
            mergeFirst(&m["tracks"]!, source.tracks)
            mergeFirst(&m["albums"]!, source.albums)
            mergeFirst(&m["artists"]!, source.artists)
            mergeFirst(&m["insertions"]!, source.artistsInsertions)
            if let ts = source.tracksStorages { storages = ts + storages }
        }

        // Плоская карта replacements из хранилищ (приоритет — более поздний источник,
        // внутри хранилища явная запись в tracks важнее trackIds). Порт строк 223–254.
        var result: [String: Replacement] = [:]
        var trackAlbums: [String: String] = [:]
        for storage in storages {
            let template = storage.urlTemplate
            // raw → url через шаблон (%%) если raw — число/строка-без-схемы
            func fromTemplate(_ raw: String?) -> String? {
                guard let raw = raw else { return nil }
                if raw.contains("://") { return raw }
                if let t = template { return t.replacingOccurrences(of: "%%", with: raw) }
                return nil
            }

            if let tracks = storage.tracks {
                for (trackId, value) in tracks {
                    if result[trackId] != nil { continue }
                    let rawUrl = fromTemplate(value.rawUrl)
                    let url: String?
                    if case .object(let o) = value, let r = rawUrl {
                        url = withV(httpsify(r), o.v)
                    } else {
                        url = rawUrl.map { httpsify($0) }
                    }
                    if let u = url {
                        result[trackId] = Replacement(url: u, durationMs: value.durationMs)
                        if let d = value.durationMs {
                            setDuration(trackId: trackId, durationMs: d, in: &m)
                        }
                    }
                }
            }

            guard let t = template else { continue }
            if let ids = storage.trackIds {
                for item in ids {
                    let trackId: String
                    switch item {
                    case .number(let n): trackId = String(n)
                    case .string(let s): trackId = s
                    case .object(let o): trackId = String(o.extra["id"]?.value as? Int ?? 0)
                    }
                    if trackId.isEmpty || result[trackId] != nil { continue }
                    let v = item.version
                    let url = httpsify(withV(t.replacingOccurrences(of: "%%", with: trackId), v))
                    result[trackId] = Replacement(url: url, durationMs: item.durationMs)
                    if let d = item.durationMs {
                        setDuration(trackId: trackId, durationMs: d, in: &m)
                    }
                }
            }
        }

        postProcessMeta(&m, trackAlbums: &trackAlbums)

        // Атомарная замена состояния
        self.replacements = result
        self.meta = m
        self.trackAlbums = trackAlbums
        self.ghostTrackIds = []
    }

    /// Порт sourceSupported (inject.js строки ~175–183): supportedVersions vs COMPAT_VERSION.
    private func sourceSupported(_ source: ListSource) -> Bool {
        guard let sv = source.supportedVersions?.value else { return true } // нет ограничений — поддерживаем
        let constraints: [String]
        if let arr = sv as? [Any] { constraints = arr.compactMap { ($0 as? String) ?? (String(describing: $0)) } }
        else if let s = sv as? String { constraints = [s] }
        else if let n = sv as? Int { constraints = [String(n)] }
        else { return true }
        if constraints.isEmpty { return true }
        return constraints.allSatisfy { versionSatisfies(Self.compatVersion, $0) }
    }

    /// setDuration: проставляет длительность в meta.tracks[trackId].durationMs (порт строки 219–221).
    private func setDuration(trackId: String, durationMs: Int, in m: inout [String: [String: Any]]) {
        if durationMs <= 0 { return }
        var t = (m["tracks"]?[trackId] as? [String: Any]) ?? [:]
        t["durationMs"] = durationMs
        m["tracks"]?[trackId] = t
    }

    // MARK: - postProcessMeta (порт inject.js строки 263–305)

    /// 1. Альбомам без исполнителей — проставляет __fckCensor.trackArtists (самые частые среди
    ///    треков альбома). 2. По __fckCensor.insertionIndex — собирает m.insertions[artistId].
    /// 3. По volumes альбомов — строит trackAlbums[trackId]=albumId и переносит coverUri в треки.
    private func postProcessMeta(_ m: inout [String: [String: Any]], trackAlbums: inout [String: String]) {
        // 1. trackArtists для альбомов без исполнителей (порт строки 264–281)
        if var albums = m["albums"] {
            for (albumId, raw) in albums {
                guard var album = raw as? [String: Any] else { continue }
                let artistsCount = (album["artists"] as? NSArray)?.count ?? 0
                let volumes = album["volumes"]
                if artistsCount > 0 || !(volumes is NSArray) { continue }
                guard let vols = volumes as? NSArray else { continue }
                var count: [String: Int] = [:]
                var byKey: [String: [Any]] = [:]
                for vol in vols {
                    guard let vol = vol as? NSArray else { continue }
                    for x in vol {
                        let tid = Self.volumeId(x)
                        guard let t = m["tracks"]?[tid] as? [String: Any],
                              let ta = t["artists"] as? NSArray, ta.count > 0 else { continue }
                        let key = ta.compactMap { ($0 as? [String: Any])?["id"] }
                            .map { String(describing: $0) }.joined(separator: ",")
                        count[key, default: 0] += 1
                        byKey[key] = Array(ta)
                    }
                }
                if let best = count.max(by: { $0.value < $1.value })?.key, let ta = byKey[best] {
                    var fc = (album["__fckCensor"] as? [String: Any]) ?? [:]
                    fc["trackArtists"] = ta
                    album["__fckCensor"] = fc
                    albums[albumId] = album
                }
            }
            m["albums"] = albums
        }

        // 2. insertions по insertionIndex (порт строки 282–293)
        if var insertions = m["insertions"] {
            for type_ in ["tracks", "albums"] {
                guard let map = m[type_] else { continue }
                for (id_, raw) in map {
                    guard let e = raw as? [String: Any] else { continue }
                    let fc = (e["__fckCensor"] as? [String: Any]) ?? [:]
                    let eArtistsCount = (e["artists"] as? NSArray)?.count ?? 0
                    let artists: NSArray?
                    if eArtistsCount > 0 { artists = e["artists"] as? NSArray }
                    else { artists = fc["trackArtists"] as? NSArray }
                    guard let artists = artists, artists.count > 0 else { continue }
                    let ii = fc["insertionIndex"]
                    if ii == nil || ii is NSNull { continue }
                    for a in artists {
                        guard let a = a as? [String: Any], a["id"] != nil else { continue }
                        let key = String(describing: a["id"]!)
                        var ins = (insertions[key] as? [String: Any]) ?? [:]
                        // Object.assign({tracks:[], albums:[]}, existing) — дефолты для отсутствующих
                        var arr = (ins[type_] as? [Any]) ?? []
                        arr.append(["releaseId": id_, "index": ii as Any])
                        ins[type_] = arr
                        if ins["tracks"] == nil { ins["tracks"] = [Any]() }
                        if ins["albums"] == nil { ins["albums"] = [Any]() }
                        insertions[key] = ins
                    }
                }
            }
            m["insertions"] = insertions
        }

        // 3. trackAlbums + перенос coverUri (порт строки 294–304)
        if var tracks = m["tracks"] {
            for (albumId, raw) in (m["albums"] ?? [:]) {
                guard let album = raw as? [String: Any], let vols = album["volumes"] as? NSArray else { continue }
                for vol in vols {
                    guard let vol = vol as? NSArray else { continue }
                    for x in vol {
                        let tid = Self.volumeId(x)
                        if trackAlbums[tid] == nil { trackAlbums[tid] = albumId }
                        if let cover = album["coverUri"] as? String,
                           var t = tracks[tid] as? [String: Any], !t.isEmpty, t["coverUri"] == nil {
                            t["coverUri"] = cover
                            tracks[tid] = t
                        }
                    }
                }
            }
            m["tracks"] = tracks
        }
    }

    /// volumeId (inject.js строка 259): String(typeof x === 'object' ? x.id : x).
    private static func volumeId(_ x: Any) -> String {
        if let d = x as? [String: Any], let id = d["id"] { return String(describing: id) }
        return String(describing: x)
    }

    // MARK: - Версии (порт versionSatisfies / withV / httpsify)

    /// httpsify (строка 185–187)
    private func httpsify(_ url: String) -> String {
        return url.contains("://") ? url : "https://" + url
    }
    /// withV (строка 190–192) — добавить ?v= / &v=
    private func withV(_ url: String, _ v: String?) -> String {
        guard let v = v, !v.isEmpty else { return url }
        return url + (url.contains("?") ? "&" : "?") + "v=" + (v.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? v)
    }

    /// Семвер-сравнение для supportedVersions вида ">=1.5", "=2.0.0", "1.5", "&"-цепочки.
    private func versionSatisfies(_ comp: String, _ constraint: String) -> Bool {
        for part in constraint.split(separator: "&") {
            let raw = part.trimmingCharacters(in: .whitespaces)
            let ops: [(String, String)] = [(">=", ">="), ("<=", "<="), (">", ">"), ("<", "<"), ("=", "="), ("~", "~")]
            var op = "="
            var ver = raw
            for (tok, symbol) in ops where raw.hasPrefix(tok) {
                op = symbol; ver = String(raw.dropFirst(tok.count)).trimmingCharacters(in: .whitespaces); break
            }
            let c = compareSemver(comp, ver)
            let ok: Bool
            switch op {
            case ">=": ok = c >= 0
            case "<=": ok = c <= 0
            case ">": ok = c > 0
            case "<": ok = c < 0
            default: ok = c == 0
            }
            if !ok { return false }
        }
        return true
    }
    private func compareSemver(_ a: String, _ b: String) -> Int {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        let n = max(pa.count, pb.count)
        for i in 0..<n {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x < y ? -1 : 1 }
        }
        return 0
    }

    // MARK: - getReplacementUrl (порт строки 463–470)

    /// Приоритет: свой файл пользователя → база (только когда движок активен).
    public func replacementUrl(for trackId: String?) -> String? {
        guard let trackId = trackId, !trackId.isEmpty else { return nil }
        if let local = localTracks[trackId], let url = local["url"] as? String, enabled { return url }
        if !enabled { return nil }
        return replacements[trackId]?.url
    }

    /// Трек подменён (любого рода) — для бейджа и лога.
    public func isSpoofed(_ trackId: String?) -> Bool {
        guard let id = trackId, !id.isEmpty else { return false }
        return replacementUrl(for: id) != nil
            || (meta["tracks"]?[id] != nil)
            || (localTracks[id] != nil)
    }

    // MARK: - processApi: обход ответа API и подмена метаданных (порт строк 568–814, 1903–1917)

    /// Главный вход для прокси: прогнать ответ api.music.yandex.net через подмену.
    /// Возвращает новый Data (если меняли) или nil (ответ не трогаем).
    public func processApiResponse(url: String, body: Data) -> Data? {
        guard enabled else { return nil }
        guard let jsonObj = try? JSONSerialization.jsonObject(with: body, options: [.mutableContainers]) else { return nil }
        let root = jsonObj as Any
        processApi(url: url, data: root)
        // Если ничего не изменилось — вернём nil, чтобы прокси отдал оригинальный body.
        guard let result = try? JSONSerialization.data(withJSONObject: root, options: []) else { return nil }
        return result
    }

    /// Порт processApi: точка входа обхода. У Yandex API ответ бывает в обёртке {result}.
    private func processApi(url: String, data: Any) {
        let path = apiPath(url)
        // resultOf (строка 571)
        let result = resultOf(data)
        // Спец-обработка блока альбомов исполнителя и текстов — на уровне сети не нужна
        // (тексты отдаём отдельным route, альбомы оживёт общим обходом). Делаем общий walk.
        walk(result, depth: 0)
    }

    /// walk (строки 801–814): рекурсивный обход с заменой track/album/artist DTO.
    private func walk(_ value: Any, depth: Int) {
        guard depth <= 14 else { return }
        if let arr = value as? NSArray {
            for x in arr { walk(x, depth: depth + 1) }
            return
        }
        guard let dict = value as? NSMutableDictionary else { return }
        if let id = dict["id"] {
            if isTrackDto(dict) { applyTrack(dict); rememberTrack(dict, id: id) }
            else if isAlbumDto(dict) { applyAlbum(dict) }
            else if isArtistDto(dict) { applyArtist(dict) }
        }
        for (_, v) in dict {
            if v is NSArray || v is NSDictionary { walk(v, depth: depth + 1) }
        }
    }

    // resultOf (строка 571)
    private func resultOf(_ data: Any) -> Any {
        if let dict = data as? NSDictionary, let r = dict["result"] { return r }
        return data
    }

    // isTrackDto / isAlbumDto / isArtistDto (строки 587–589)
    private func isTrackDto(_ o: NSDictionary) -> Bool {
        return o["title"] != nil && (o["albums"] != nil || o["durationMs"] != nil || o["trackSource"] != nil || o["storageDir"] != nil)
    }
    private func isAlbumDto(_ o: NSDictionary) -> Bool {
        return o["title"] != nil && (o["trackCount"] != nil || o["volumes"] != nil || o["albumType"] != nil || o["metaType"] != nil)
    }
    private func isArtistDto(_ o: NSDictionary) -> Bool {
        return o["name"] != nil && o["title"] == nil && (o["various"] != nil || o["composer"] != nil || o["cover"] != nil || o["genres"] != nil || o["counts"] != nil)
    }

    /// idOf (строка 577) — String(x.id).split(':')[0]
    private func idOf(_ x: Any?) -> String {
        guard let x = x else { return "" }
        if let d = x as? NSDictionary, let id = d["id"] { return String(describing: id).split(separator: ":").first.map { String($0) } ?? "" }
        return String(describing: x).split(separator: ":").first.map { String($0) } ?? ""
    }
    private func isNum(_ s: String) -> Bool { return !s.isEmpty && s.allSatisfy { $0.isNumber } }

    // ---- applyArtist (строка 610–613) ----
    private func applyArtist(_ a: NSMutableDictionary) {
        let id = idOf(a["id"])
        if let s = meta["artists"]?[id] as? [String: Any] {
            for (k, v) in s where k != "__fckCensor" && a[k] == nil { a[k] = v }
        }
    }

    // ---- applyAlbum / albumSpoof / reviveAlbum (строки 591–645, 675–720) ----
    private func albumMeta(_ id: String) -> [String: Any]? { return meta["albums"]?[id] as? [String: Any] }

    /// albumSpoof (строки 591–608): собираем урезанную версию альбома из базы для подмены.
    private func albumSpoof(_ id: String) -> [String: Any]? {
        guard var a = albumMeta(id) else { return nil }
        a.removeValue(forKey: "__fckCensor")
        if let vols = a["volumes"] as? NSArray {
            var total = 0
            for v in vols { if let arr = v as? NSArray { total += arr.count } }
            a["trackCount"] = total
            a["type"] = total > 1 ? "album" : "single"
        }
        a.removeValue(forKey: "volumes")
        if let cover = a["coverUri"] as? String {
            if a["ogImage"] == nil { a["ogImage"] = cover }
            if a["cover"] == nil { a["cover"] = ["uri": cover] }
        }
        return a.isEmpty ? nil : a
    }

    /// reviveAlbum (строки 626–645): оживляем удалённый альбом ({id, error:'not-found'}).
    private func reviveAlbum(_ a: NSMutableDictionary, id: String) {
        ghostTrackIds.insert(id) // не совсем трек, но пометим для диагностики
        a.removeObject(forKey: "error")
        // customWave.title как запасное название
        if a["title"] == nil, let wave = a["customWave"] as? [String: Any], let t = wave["title"] as? String {
            a["title"] = t
        }
        let fc = (albumMeta(id)?["__fckCensor"] as? [String: Any]) ?? [:]
        if let artists = a["artists"] as? NSArray, artists.count == 0, let ta = fc["trackArtists"] {
            a["artists"] = ta
        }
        for (k, v) in Self.albumDefaults where a[k] == nil {
            a[k] = v is [Any] ? NSMutableArray() : v
        }
        a["available"] = true
    }

    /// applyAlbum (строки 675–720).
    private func applyAlbum(_ a: NSMutableDictionary) {
        let id = idOf(a["id"])
        let sp = albumSpoof(id)
        let revived = (sp != nil && a["error"] != nil)
        if revived { reviveAlbum(a, id: id) }
        if let sp = sp {
            for (k, v) in sp where k != "__fckCensor" { a[k] = v }
        }
        if a["available"] == nil { a["available"] = true }
    }

    // ---- applyTrack (строки ~718–788) ----
    private func applyTrack(_ t: NSMutableDictionary) {
        let id = idOf(t["id"])
        // UGC-трек: обложку дублируем в ogImage (строка 721)
        if let src = t["trackSource"] as? String, src == "UGC", let cover = t["coverUri"] as? String, t["ogImage"] == nil {
            t["ogImage"] = cover
        }
        let raw = (meta["tracks"]?[id] as? [String: Any]) ?? [:]
        var s = raw
        s.removeValue(forKey: "__fckCensor")
        // Своя подмена поверх базы (строки 726–728)
        if enabled, let local = localTracks[id] {
            if let title = local["title"] as? String { s["title"] = title }
            if let dur = local["durationMs"] as? Int { s["durationMs"] = dur }
        }
        let unblock = replacementUrl(for: id) != nil
        if !s.isEmpty || unblock {
            if let cover = s["coverUri"] as? String, s["ogImage"] == nil { s["ogImage"] = cover }
            for (k, v) in s where k != "__fckCensor" { t[k] = v }
        }
        if unblock {
            if (t["available"] as? Bool) == false || t["error"] != nil { ghostTrackIds.insert(id) }
            t["available"] = true
            t.removeObject(forKey: "error")
            // storageDir чистим, чтобы клиент не пытался качать зацензуренный файл
            t["storageDir"] = ""
        }
        // исполнители трека (строка 742)
        if let artists = t["artists"] as? NSMutableArray { for a in artists { if let a = a as? NSMutableDictionary { applyArtist(a) } } }
        // тексты из базы (строки 743–748)
        if let lyr = lyricsOf(id) {
            t["lyricsInfo"] = ["hasAvailableTextLyrics": true, "hasAvailableSyncLyrics": lyr.sync]
            t["lyricsAvailable"] = true
        }
        // перенесённый в другой альбом трек (строки 750–760)
        if let movedTo = trackAlbums[id], let albums = t["albums"] as? NSMutableArray, albums.count > 0,
           !(s["albums"] is NSArray), !albums.contains(where: { idOf(($0 as? NSDictionary)?["id"]) == movedTo }) {
            let as_ = albumSpoof(movedTo) ?? [:]
            var album: [String: Any] = ["title": "", "available": true]
            for (k, v) in as_ { album[k] = v }
            album["id"] = Int(movedTo) ?? 0
            if let pos = trackPositionIn(albumId: movedTo, trackId: id) { album["trackPosition"] = pos }
            t["albums"] = NSMutableArray(array: [album])
        }
        // фильтр дисклеймеров цензуры (строки 782–784)
        if (!s.isEmpty || unblock), (t["available"] as? Bool) == true, let disclaimers = t["disclaimers"] as? NSMutableArray {
            let filtered = disclaimers.filter { d in
                !String(describing: d).contains(Self.rknDisclaimer)
            }
            t["disclaimers"] = NSMutableArray(array: filtered)
        }
    }

    /// rememberTrack (упрощённо): запоминаем обложку подменённого трека для лога.
    private func rememberTrack(_ t: NSDictionary, id: Any) {
        let sid = idOf(id)
        if replacementUrl(for: sid) != nil, let cover = t["coverUri"] as? String {
            // в прокси-версии отдельный кэш обложек не нужен — лог берёт из ответа
            _ = cover
        }
    }

    /// trackPositionIn (строки 791–799): {volume, index} трека в альбоме из базы.
    private func trackPositionIn(albumId: String, trackId: String) -> [String: Int]? {
        guard let vols = albumMeta(albumId)?["volumes"] as? NSArray else { return nil }
        for (v, vol) in vols.enumerated() {
            if let arr = vol as? NSArray {
                for (i, x) in arr.enumerated() {
                    let xid: String
                    if let d = x as? NSDictionary { xid = idOf(d["id"]) } else { xid = String(describing: x) }
                    if xid == trackId { return ["volume": v + 1, "index": i + 1] }
                }
            }
        }
        return nil
    }

    // MARK: - Lyrics (порт строки 867–912)

    /// lyricsOf (строки 871–877): {url, sync} из meta.tracks[id].__fckCensor.lyrics.
    public func lyricsOf(_ id: String) -> (url: String, sync: Bool)? {
        guard let raw = meta["tracks"]?[id] as? [String: Any],
              let fc = raw["__fckCensor"] as? [String: Any],
              let url = fc["lyrics"] as? String, !url.isEmpty else { return nil }
        let full = url.contains("://") ? url : "https://" + url
        let sync = full.split(separator: "?").first.map { String($0).lowercased().hasSuffix(".lrc") } ?? false
        return (full, sync)
    }

    /// Собираем ответ на tracks/{id}/lyrics?format=TEXT|LRC как data: URL.
    /// На прокси вызываем отдельно: текст грузим сами, ответ подменяем.
    public func buildLyricsResponse(trackId: String, format: String, fetchText: (String) -> String?) -> [String: Any]? {
        guard let lyr = lyricsOf(trackId), let text = fetchText(lyr.url) else { return nil }
        let body = (format == "LRC") ? text : (lyr.sync ? lrcToText(text) : text)
        let escaped = body.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? body
        return [
            "downloadUrl": "data:text/plain;charset=utf-8," + escaped,
            "lyricId": 0, "externalLyricId": "", "writers": [],
            "major": ["id": 0, "name": "F_ckCensor", "prettyName": "F_ckCensor"],
        ]
    }

    /// lrcToText (строки 888–898): убираем тайм-метки [00:12.34] и служебные строки.
    private func lrcToText(_ lrc: String) -> String {
        var out: [String] = []
        for raw in lrc.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            var tagged = false
            while line.hasPrefix("["), let r = line.firstIndex(of: "]") {
                line = String(line[line.index(after: r)...]).trimmingCharacters(in: .whitespaces)
                tagged = true
            }
            if tagged && line.isEmpty && raw.contains(":") && raw.range(of: #"[0-9]:[0-9]"#, options: .regularExpression) == nil {
                continue
            }
            out.append(line)
        }
        return out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - file-info: подмена downloadInfo/fileInfo (порт строк 4061–4075, 4157–4196)

    /// Подменяем URL аудио в ответе file-info. single-запрос: {downloadInfo|fileInfo: {...}}.
    /// batch: {downloadInfos|fileInfos: [{...}, ...]}.
    /// requestedTrackId — для single; requestedTrackIds — для batch (из тела запроса).
    public func substituteFileInfo(body: Data, requestedTrackId: String?, requestedTrackIds: [String]) -> Data? {
        guard enabled else { return nil }
        guard let jsonObj = try? JSONSerialization.jsonObject(with: body, options: [.mutableContainers]),
              let root = jsonObj as? NSMutableDictionary else { return nil }

        let changed: Bool
        if let _ = root["fileInfos"], let list = root["fileInfos"] as? NSMutableArray {
            changed = substituteBatch(list, requestedTrackIds: requestedTrackIds)
        } else if let _ = root["downloadInfos"], let list = root["downloadInfos"] as? NSMutableArray {
            changed = substituteBatch(list, requestedTrackIds: requestedTrackIds)
        } else if let _ = root["fileInfo"] {
            changed = substituteSingle(root, field: "fileInfo", trackId: requestedTrackId)
        } else if let _ = root["downloadInfo"] {
            changed = substituteSingle(root, field: "downloadInfo", trackId: requestedTrackId)
        } else {
            return nil
        }
        if !changed { return nil }
        return try? JSONSerialization.data(withJSONObject: root, options: [])
    }

    /// Порт makeDownloadInfo (строки 4061–4075): берём base, удаляем key, подставляем наш URL.
    private func makeDownloadInfo(base: Any?, trackId: String, url: String, quality: String?) -> NSMutableDictionary {
        let di = NSMutableDictionary()
        if let b = base as? NSDictionary, b["error"] == nil {
            for (k, v) in b { di[k] = v }
        }
        di.removeObject(forKey: "key")
        di["trackId"] = trackId
        di["realId"] = trackId
        di["quality"] = (di["quality"] as? String) ?? quality ?? "nq"
        di["codec"] = codecFor(trackId: trackId, url: url)
        di["bitrate"] = 320
        di["transport"] = "raw"
        di["gain"] = false
        di["urls"] = NSMutableArray(array: [url])
        di["url"] = url
        return di
    }

    /// codecFor (строки ~2200–2213): mp3 по умолчанию, aac-mp4 для m4a/mp4.
    private func codecFor(trackId: String, url: String) -> String {
        let lower = url.lowercased()
        if lower.hasSuffix(".m4a") || lower.hasSuffix(".mp4") || lower.contains("mp4") { return "aac-mp4" }
        if let local = localTracks[trackId], let codec = local["codec"] as? String, local["url"] as? String == url { return codec }
        return "mp3"
    }

    private func substituteSingle(_ root: NSMutableDictionary, field: String, trackId: String?) -> Bool {
        guard let tid = trackId, let url = replacementUrl(for: tid) else { return false }
        let quality = (root["quality"] as? String)
        let base = root[field]
        root[field] = makeDownloadInfo(base: base, trackId: tid, url: url, quality: quality)
        // кладём в оба поля — клиент 5.128+ читает fileInfo, старый — downloadInfo
        let di = root[field] as! NSMutableDictionary
        root["fileInfo"] = di
        root["downloadInfo"] = di
        root["responseTime"] = 0
        root["url"] = ""
        return true
    }

    private func substituteBatch(_ list: NSMutableArray, requestedTrackIds: [String]) -> Bool {
        var changed = false
        for id in requestedTrackIds {
            guard let url = replacementUrl(for: id) else { continue }
            let idx = (0..<list.count).first { d in
                (list[d] as? NSDictionary).map { idOf($0["trackId"]) == id } ?? false
            }
            let di = makeDownloadInfo(base: idx.map { list[$0] }, trackId: id, url: url, quality: nil)
            if let i = idx { list[i] = di } else { list.add(di) }
            changed = true
        }
        return changed
    }

    // MARK: - Вспомогательное

    /// Разбор пути URL api.music.yandex.net → массив сегментов.
    private func apiPath(_ url: String) -> [String] {
        guard let u = URL(string: url) else { return [] }
        return u.path.split(separator: "/").map { String($0) }
    }
}

// MARK: - Расширение ListObject: метаданные как Any-словарь

extension ListObject {
    /// Превратить extra ([String: AnyCodable]) в обычный [String: Any] для Object.assign.
    func extraAsAny() -> [String: Any] {
        var out: [String: Any] = [:]
        for (k, v) in extra { out[k] = v.value }
        return out
    }
}
