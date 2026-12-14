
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
        // SecIdentityCreate убран на iOS; из in-memory bundle-ключа SecIdentity не создать
        // (SecIdentityCreateWithCertificate ищет ключ в keychain). Bundle-путь отдаёт
        // sec_identity_t напрямую через secIdentity(forHost:) ниже. Здесь — только RootCA (keychain).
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

    /// sec_identity_t из bundle leaf-сертификата + ключа (openssl).
    ///
    /// Apple Developer (Network framework): `sec_identity_create(_ identity: SecIdentity) -> sec_identity_t?`
    /// принимает ОДИН SecIdentity — прямого API вида (cert, key) НЕТ (есть лишь
    /// `sec_identity_create_with_certificates(SecIdentity, CFArray)` для добивки цепочки).
    ///
    /// Значит нужен SecIdentity. `SecIdentityCreateWithCertificate(_, cert, &identity)` (Security,
    /// macOS 10.5+/iOS) создаёт его, НО ищет приватный ключ в keychain по сертификату —
    /// in-memory ключ из bundle он не найдёт. Поэтому bundle-ключ (SEC1 DER от openssl)
    /// сначала импортируем в keychain (SecKeyCreateWithData + kSecAttrIsPermanent + общий
    /// access-group), и тогда SecIdentityCreateWithCertificate его найдёт.
    private static func secIdentityFromBundle(host: String) -> sec_identity_t? {
        guard let certURL = Bundle.main.url(forResource: "leaf", withExtension: "der"),
              let keyURL = Bundle.main.url(forResource: "leaf-key", withExtension: "der"),
              let certDER = try? Data(contentsOf: certURL),
              let keyDER = try? Data(contentsOf: keyURL),
              let cert = SecCertificateCreateWithData(nil, certDER as CFData) else { return nil }

        // SEC1 ECPrivateKey DER → SecKey + persist в keychain (kSecAttrIsPermanent), чтобы
        // SecIdentityCreateWithCertificate нашёл ключ. SEC1 DER — это формат, который отдаёт
        // SecKeyCopyExternalRepresentation, значит SecKeyCreateWithData его принимает
        // (Apple: kSecAttrIsPermanent — «store the key in the default keychain»).
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrIsPermanent as String: true,
            kSecAttrLabel as String: "fc.leaf.bundle." + host,
            kSecAttrAccessGroup as String: RootCA.keychainAccessGroup,
        ]
        var error: Unmanaged<CFError>?
        guard SecKeyCreateWithData(keyDER as CFData, attrs as CFDictionary, &error) != nil else {
            NSLog("[FC] SecKeyCreateWithData (bundle import) failed: \(error?.takeRetainedValue().localizedDescription ?? "?") — fallback на RootCA")
            return nil
        }

        // SecIdentityCreateWithCertificate(allocator, cert, &identity) -> OSStatus.
        // Ищет приватный ключ в keychain по сертификату; errSecSuccess — ключ найден.
        var identity: SecIdentity?
        let status = SecIdentityCreateWithCertificate(kCFAllocatorDefault, cert, &identity)
        guard status == errSecSuccess, let identity = identity else {
            NSLog("[FC] SecIdentityCreateWithCertificate failed (osStatus \(status)) — fallback на RootCA")
            return nil
        }
        return sec_identity_create(identity)
    }

    /// sec_identity_t для NWParameters TLS (Network.framework).
    /// Сначала bundle (openssl cert+key → keychain import → SecIdentity → sec_identity_create),
    /// затем RootCA (SecIdentity из keychain → sec_identity_create).
    public static func secIdentity(forHost host: String = "api.music.yandex.net") -> sec_identity_t? {
        if let id = secIdentityFromBundle(host: host) { return id }
        guard let identity = RootCA.shared.leafIdentity(forHost: host) else { return nil }
        return sec_identity_create(identity)
    }
}
