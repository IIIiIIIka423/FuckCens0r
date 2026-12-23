//  CertAuthority.swift
//  FuckCensorCore — загрузка CA и leaf-сертификатов для MITM.
//
//  Сертификаты генерирует Scripts/generate-ca.sh (OpenSSL) и встраиваются в bundle
//  приложения и Network Extension как ресурсы (leaf.p12, ca.pem, ca.der — см. project.yml).
//  leaf.p12 (PKCS#12: cert+приватный ключ) — чтобы на iOS получить SecIdentity через
//  SecPKCS12Import: SecIdentityCreateWithCertificate на iOS недоступен (macOS-only),
//  а in-memory cert+key в SecIdentity иначе не связать.
//
//  Это надёжнее, чем собирать X.509 DER руками в Swift: OpenSSL-сертификаты проверены
//  валидатором (openssl verify) и стандартным парсером iOS.
//
//  Если bundle-сертификатов нет (скрипт не запускали) — fallback на RootCA.swift
//  (runtime-генерация EC P-256 + ручная DER). Так приложение работает в любом случае.

import Foundation
import Security
import Network

public enum CertAuthority {

    /// SecIdentity для TLS-слушателя: leaf-сертификат + его приватный ключ.
    /// Источник: bundle-ресурсы (openssl .p12 → SecPKCS12Import) → fallback RootCA (runtime).
    public static func leafIdentity(forHost host: String = "api.music.yandex.net") -> SecIdentity? {
        // На iOS SecIdentity создаётся только через SecPKCS12Import (.p12) или ищется в keychain
        // по сертификату (SecItemCopyMatching kSecClassIdentity). In-memory cert+key связать нельзя.
        // Bundle-путь отдаёт sec_identity_t через secIdentity(forHost:); здесь — только RootCA.
        return RootCA.shared.leafIdentity(forHost: host)
    }

    /// PEM корневого CA — для экспорта и установки в доверенные на устройстве.
    public static func caPEM() -> Data? {
        if let url = Bundle.main.url(forResource: "ca", withExtension: "pem") {
            return try? Data(contentsOf: url)
        }
        // fallback: DER из RootCA
        return try? RootCA.shared.caCertDER()
    }

    /// DER корневого CA (для экспорта как .cer — iOS так устанавливает профиль).
    public static func caDER() -> Data? {
        if let url = Bundle.main.url(forResource: "ca", withExtension: "der") {
            return try? Data(contentsOf: url)
        }
        return try? RootCA.shared.caCertDER()
    }

    /// Готов ли CA (есть leaf-identity) — для статуса в UI.
    public static var isReady: Bool { secIdentity() != nil }

    // MARK: - Bundle (openssl)

    /// sec_identity_t из bundle leaf.p12 (openssl pkcs12 -export).
    ///
    /// На iOS НЕТ API «создать SecIdentity из cert+key»:
    ///   • `SecIdentityCreateWithCertificate` — macOS-only (macOS 10.5+, Apple Developer).
    ///   • `SecIdentityCreate` — убран.
    /// Единственный задокументированный iOS-путь — `SecPKCS12Import` (iOS 5.0+): он принимает
    /// .p12, сам кладёт ключ в keychain, сам связывает его с сертификатом и возвращает готовый
    /// SecIdentity в `kSecImportItemIdentity`. Дальше — `sec_identity_create(identity)`.
    private static func secIdentityFromBundle(host: String) -> sec_identity_t? {
        guard let p12URL = Bundle.main.url(forResource: "leaf", withExtension: "p12"),
              let p12Data = try? Data(contentsOf: p12URL) else { return nil }

        // Passphrase на bundle-leaf: фиксированная (сертификат встроен в бинарник приложения,
        // приватность обеспечивается sandbox/keychain, а не паролем .p12).
        let options: [String: Any] = [
            kSecImportExportPassphrase as String: leafP12Passphrase,
        ]
        var importedItems: CFArray?
              let status = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &importedItems)
        guard status == errSecSuccess,
              let items = importedItems as? [[String: Any]] else {
            NSLog("[FC] SecPKCS12Import failed (osStatus \(status)) — fallback на RootCA")
            return nil
        }

        guard let rawIdentity = items.first?[kSecImportItemIdentity as String] else {
            NSLog("[FC] SecPKCS12Import failed (osStatus \(status)) — fallback на RootCA")
            return nil
        }

        let identity = rawIdentity as! SecIdentity
        return sec_identity_create(identity)

    /// Passphrase bundle-leaf.p12. Менять вместе с -passout в Scripts/generate-ca.sh.
    private static let leafP12Passphrase = "fcensor-leaf-bundle"

    /// sec_identity_t для NWParameters TLS (Network.framework).
    /// Сначала bundle (openssl cert+key → keychain import → SecIdentity → sec_identity_create),
    /// затем RootCA (SecIdentity из keychain → sec_identity_create).
    public static func secIdentity(forHost host: String = "api.music.yandex.net") -> sec_identity_t? {
        if let id = secIdentityFromBundle(host: host) { return id }
        guard let identity = RootCA.shared.leafIdentity(forHost: host) else { return nil }
        return sec_identity_create(identity)
    }
}
