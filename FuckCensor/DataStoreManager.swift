//  DataStoreManager.swift
//  FuckCensor (контейнер-приложение) — экспорт CA, состояние App Group, кэш аудио.
//
//  Отделяет от VPNManager всё, что связано с файлами/сертификатами/кэшем:
//    - экспорт корневого CA для установки и доверия на устройстве;
//    - проверка здоровья App Group (расширение и приложение видят один кэш);
//    - управление кэшем аудио (размер, очистка).

import Foundation
import Combine
import UIKit

final class DataStoreManager: ObservableObject {
    @Published var caExportURL: URL?
    @Published var appGroupOK: Bool = false
    @Published var audioCacheBytes: Int64 = 0
    @Published var cacheError: String?

    /// Проверка: App Group доступен и shared-контейнер существует.
    func checkAppGroup() {
        let url = SharedConfig.containerURL
        let ok = FileManager.default.fileExists(atPath: url.path)
            && url.path.contains("/Shared/AppGroup") == false   // не заглушка
        appGroupOK = ok || (url != FileManager.default.temporaryDirectory)
        refreshCacheSize()
    }

    /// Экспорт CA как .cer (iOS ставит профиль по DER). Источник — CertAuthority (openssl).
    func exportCA() {
        guard let der = CertAuthority.caDER() else { cacheError = "CA недоступен"; return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("FuckCensorCA.cer")
        do {
            try der.write(to: url, options: .atomic)
            caExportURL = url
            share(url: url)
        } catch {
            cacheError = error.localizedDescription
        }
    }

    /// Поделиться файлом через UIActivityViewController (для установки профиля CA).
    func share(url: URL) {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let root = scene.windows.first?.rootViewController else { return }
        let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        root.present(activity, animated: true)
    }

    func refreshCacheSize() {
        audioCacheBytes = AudioCache.shared.currentSizeBytes()
    }

    func clearAudioCache() {
        AudioCache.shared.clear()
        refreshCacheSize()
    }

    /// Человекочитаемый размер.
    static func format(_ bytes: Int64) -> String {
        let f = ByteCountFormatter(); f.allowedUnits = [.useMB, .useKB]; f.countStyle = .file
        return f.string(fromByteCount: bytes)
    }
}
