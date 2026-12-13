//  CertAuthority.swift
//  FuckCensorCore — загрузка CA и leaf-сертификатов для MITM.
//
//  Сертификаты генерирует Scripts/generate-ca.sh (OpenSSL) и встраиваются в bundle
//  приложения и Network Extension как ресурсы (leaf.der, leaf-key.der, ca.pem — см. project.yml).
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
    /// Источник: bundle-ресурсы (openssl) → fallback RootCA (runtime).
    public static func leafIdentity(forHost host: String = "api.music.yandex.net") -> SecIdentity? {
        if let id = identityFromBundle(host: host) { return id }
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
    public static var isReady: Bool { leafIdentity() != nil }

    // MARK: - Bundle (openssl)

    private static func identityFromBundle(host: String) -> SecIdentity? {
        guard let certURL = Bundle.main.url(forResource: "leaf", withExtension: "der"),
              let keyURL = Bundle.main.url(forResource: "leaf-key", withExtension: "der"),
              let certDER = try? Data(contentsOf: certURL),
              let keyDER = try? Data(contentsOf: keyURL),
              let cert = SecCertificateCreateWithData(nil, certDER as CFData) else { return nil }

        // SEC1 ECPrivateKey DER → SecKey. Это формат, который отдаёт SecKeyCopyExternalRepresentation,
        // значит SecKeyCreateWithData его принимает.
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: 256,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(keyDER as CFData, attrs as CFDictionary, &error) else {
            NSLog("[FC] SecKeyCreateWithData failed: \(error?.takeRetainedValue().localizedDescription ?? "?") — fallback на RootCA")
            return nil
        }
        return SecIdentityCreate(kCFAllocatorDefault, cert, key)
    }

    /// sec_identity_t для NWParameters TLS (Network.framework). Из SecIdentity.
    public static func secIdentity(forHost host: String = "api.music.yandex.net") -> sec_identity_t? {
        guard let identity = leafIdentity(forHost: host) else { return nil }
        var cert: SecCertificate?
        var key: SecKey?
        SecIdentityCopyCertificate(identity, &cert)
        SecIdentityCopyPrivateKey(identity, &key)
        if let c = cert, let k = key { return sec_identity_create(c, k) }
        return nil
    }
}
