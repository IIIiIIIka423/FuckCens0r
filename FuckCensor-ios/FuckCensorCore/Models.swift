//  ListV2.swift
//  FuckCensor — iOS-порт логики подмены из assets/inject.js (parseListV2, строки 206–257).
//
//  Модели базы замен list_v2.json из https://github.com/fcensor-data/FkCensorData.
//  Формат намеренно «рыхлый»: значение трека бывает строкой (URL), числом (id в шаблон)
//  или объектом { url, v, durationMs }. Поэтому декодирование ручное, не Codable-автомат.

import Foundation

// MARK: - Гибкое значение: строка / число / объект

/// Значение поля в list_v2.json: строка, целое или объект.
/// В inject.js это просто «typeof value === 'object' ? value.url : value».
public enum ListValue: Decodable {
    case string(String)
    case number(Int)
    case object(ListObject)

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { self = .string(s); return }
        if let n = try? c.decode(Int.self) { self = .number(n); return }
        if let n = try? c.decode(Double.self) {
            // id в base64-форме trackIds приходит числом с плавающей точкой — округляем
            self = .number(Int(n)); return
        }
        let o = try c.decode(ListObject.self)
        self = .object(o)
    }

    /// URL из значения: объект → value.url, иначе само значение как строка.
    public var rawUrl: String? {
        switch self {
        case .string(let s): return s
        case .number(let n): return String(n)
        case .object(let o): return o.url
        }
    }
    /// Версия файла (v) — только у объекта.
    public var version: String? {
        if case .object(let o) = self { return o.v }
        return nil
    }
    /// Длительность (durationMs) — только у объекта.
    public var durationMs: Int? {
        if case .object(let o) = self { return o.durationMs }
        return nil
    }
}

/// Объект-значение трека/хранилища в list_v2.json.
/// Поля опциональные: у трека есть url/v/durationMs, у альбома — title/coverUri/artists/volumes и т.д.
/// Поле __fckCensor несёт служебные пометки (insertionIndex, replaceArtistsInAlbumVolumes, lyrics, trackArtists).
public struct ListObject: Decodable {
    public var url: String?
    public var v: String?
    public var durationMs: Int?
    // метаданные трека/альбома/исполнителя — храним как есть, в JSON-словарь
    public var extra: [String: AnyCodable] = [:]

    // Поля, которыеwalk читает напрямую у альбомов/треков
    public var title: String? { extra["title"]?.value as? String }
    public var coverUri: String? { extra["coverUri"]?.value as? String }
    public var ogImage: String? { extra["ogImage"]?.value as? String }
    public var year: Int? { extra["year"]?.value as? Int }
    public var releaseDate: String? { extra["releaseDate"]?.value as? String }
    public var artists: [AnyCodable]? { extra["artists"]?.value as? [AnyCodable] }
    public var volumes: [AnyCodable]? { extra["volumes"]?.value as? [AnyCodable] }
    public var lyrics: String? {
        if let fc = extra["__fckCensor"]?.value as? [String: AnyCodable] { return fc["lyrics"]?.value as? String }
        return nil
    }
    public var insertionIndex: Int? {
        if let fc = extra["__fckCensor"]?.value as? [String: AnyCodable] {
            if case .some(let v) = fc["insertionIndex"]?.value { return (v as? Int) }
        }
        return nil
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AnyKey.self)
        url = try? c.decode(String.self, forKey: AnyKey(stringValue: "url"))
        v = try? c.decode(String.self, forKey: AnyKey(stringValue: "v"))
        durationMs = try? c.decode(Int.self, forKey: AnyKey(stringValue: "durationMs"))
        for key in c.allKeys {
            if let s = key.stringValue { extra[s] = try? c.decode(AnyCodable.self, forKey: key) }
        }
    }
}

/// Ключ декодирования, принимающий и строку, и число (id в JSON бывают числами).
public struct AnyKey: CodingKey {
    public var stringValue: String?
    public var intValue: Int?
    public init(stringValue: String) { self.stringValue = stringValue; self.intValue = Int(stringValue) }
    public init?(intValue: Int) { self.intValue = intValue; self.stringValue = String(intValue) }
    public init(stringValue: String?, intValue: Int?) { self.stringValue = stringValue; self.intValue = intValue }
}

/// Запись хранилища: urlTemplate + tracks{ id → value } + trackIds[].
public struct TracksStorage: Decodable {
    public let urlTemplate: String?
    public let tracks: [String: ListValue]?
    public let trackIds: [ListValue]?
}

/// Источник в sources[]: supportedVersions + карты метаданных + tracksStorages[].
public struct ListSource: Decodable {
    public var supportedVersions: AnyCodable?        // строка, число или массив
    public var tracks: [String: ListObject]?
    public var albums: [String: ListObject]?
    public var artists: [String: ListObject]?
    public var artistsInsertions: [String: ListObject]?
    public var tracksStorages: [TracksStorage]?
}

/// Корень list_v2.json: { sources: [...] }.
public struct ListV2: Decodable {
    public let sources: [ListSource]
}

// MARK: - AnyCodable: оборачивание произвольного JSON для метаданных

/// Универсальная обёртка над любым JSON-значением (объект/массив/строка/число/bool/null).
/// Нужна потому, что метаданные треков/альбомов в list_v2.json — произвольная структура,
/// и подмена метаданных работает как Object.assign (ссылается на исходные объекты).
public enum AnyCodable: Decodable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([AnyCodable])
    case object([String: AnyCodable])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null; return }
        if let b = try? c.decode(Bool.self) { self = .bool(b); return }
        if let n = try? c.decode(Double.self) { self = .number(n); return }
        if let s = try? c.decode(String.self) { self = .string(s); return }
        if let a = try? c.decode([AnyCodable].self) { self = .array(a); return }
        let o = try c.decode([String: AnyCodable].self)
        self = .object(o)
    }

    /// Извлечение «как Any» — для подмены метаданных и сериализации обратно в JSON.
    public var value: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .number(let n): return n
        case .string(let s): return s
        case .array(let a): return a.map { $0.value }
        case .object(let o):
            var d = [String: Any](minimumCapacity: o.count)
            for (k, v) in o { d[k] = v.value }
            return d
        }
    }

    /// Сериализация обратно в Data (JSON). Используется при отдаче подменённого ответа.
    public func jsonData() -> Data? {
        return try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
    }
}

/// Запись заменённого трека: URL аудио + длительность (если есть).
public struct Replacement: Codable, Equatable {
    public var url: String
    public var durationMs: Int?

    public init(url: String, durationMs: Int? = nil) {
        self.url = url
        self.durationMs = durationMs
    }
}

/// Полная мета-карта после parseListV2: tracks/albums/artists/insertions/trackAlbums.
/// Значения — AnyCodable, потому что walk делает Object.assign(target, source) без схемы.
public struct MetaMaps {
    public var tracks: [String: AnyCodable] = [:]
    public var albums: [String: AnyCodable] = [:]
    public var artists: [String: AnyCodable] = [:]
    public var insertions: [String: AnyCodable] = [:]
    public var trackAlbums: [String: String] = [:]
}
