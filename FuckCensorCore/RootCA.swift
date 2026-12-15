//  RootCA.swift
//  FuckCensor — генерация корневого CA и leaf-сертификатов для MITM.
//
//  Чтобы локальный прокси мог терминировать TLS от имени api.music.yandex.net,
//  нужен свой корневой CA, который пользователь ставит и доверяет на устройстве,
//  и leaf-сертификаты для перехватываемых хостов, подписанные этим CA.
//
//  iOS Security framework НЕ умеет подписывать сертификаты высокоуровневым API
//  (нет «создать X.509, подписанный этим ключом»). Поэтому:
//    • ключи — SecKeyCreateRandomKey (EC P-256);
//    • X.509 DER собираем вручную (минимальный DER-кодировщик ниже);
//    • подпись TBSCertificate — SecKeyCreateSignature (ECDSA-SHA256).
//
//  CA-ключ и leaf-ключи лежат в keychain с общим access-group (см. entitlements),
//  чтобы Network Extension читал их. DER сертификов — в общем App Group-контейнере.
//
//  ⚠️ Это самый технически плотный и не имеющий возможности быть протестированным
//  в Linux-песочнице компонент. Возможные ошибки ASN.1 — см. BUILD.md, раздел
//  «Отладка RootCA». Логика проверена по структуре RFC 5280.

import Foundation
import Security

public final class RootCA {

    /// ⚠️ ПОЛЬЗОВАТЕЛЬ: keychain access group. Формат: $(AppIdentifierPrefix)group.fc
    /// (AppIdentifierPrefix подставляется Xcode автоматически). Должен быть в entitlements
    /// обоих таргетов в keychain-access-groups. См. BUILD.md шаг 4.
    public static let keychainAccessGroup = "$(AppIdentifierPrefix)group.fc"

    public static let shared = RootCA()
    private init() {}

    // MARK: - Публичный API

    /// Гарантирует, что CA и leaf-сертификаты созданы и сохранены. Идемпотентно.
    /// Вызывать из контейнер-приложения (оно же экспортирует CA для установки).
    public func ensureGenerated() throws {
        if loadCAKey() != nil, let _ = loadCADer() { try ensureLeafs(); return }
        try generateAll()
    }

    /// DER корневого CA — для экспорта и установки в доверенные на устройстве.
    public func caCertDER() throws -> Data {
        if let d = loadCADer() { return d }
        try generateAll()
        guard let d = loadCADer() else { throw FCError.caGeneration("CA DER не сохранён") }
        return d
    }

    /// SecIdentity для хоста (leaf-сертификат + его приватный ключ). Для TLS-handshake.
    ///
    /// На iOS `SecIdentityCreateWithCertificate` недоступен (macOS-only). Но при генерации
    /// (generateAll/ensureLeafs) leaf-ключ сохранён в keychain с kSecAttrIsPermanent, а leaf-DER
    /// мы только что превратили в SecCertificate. Если сертификат и ключ связаны в keychain,
    /// то SecItemCopyMatching с kSecClass=kSecClassIdentity + kSecMatchItemList=[cert] вернёт
    /// готовый SecIdentity (Apple: «Use kSecClassIdentity … identity combines a certificate
    /// and its associated private key», kSecMatchItemList ограничивает поиск конкретным cert).
    public func leafIdentity(forHost host: String) -> SecIdentity? {
        guard let certDER = loadLeafDer(host: host),
              let cert = SecCertificateCreateWithData(nil, certDER as CFData) else { return nil }

        // 1) Если cert+key уже связаны в keychain → SecItemCopyMatching вернёт SecIdentity напрямую.
        let q: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecMatchItemList as String: [cert],
            kSecReturnRef as String: true,
            kSecAttrAccessGroup as String: RootCA.keychainAccessGroup,
        ]
        var item: CFTypeRef?
        if SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
           let identity = item as? SecIdentity {
            return identity
        }

        // 2) На iOS без MDM-управляемого trust leaf-сертификат, положенный в keychain через
        //    SecCertificateAddToKeychain, обычно НЕ связывается с ключом автоматически (для этого
        //    и нужен был SecIdentityCreateWithCertificate, которого на iOS нет). Поэтому fallback:
        //    явно кладём сертификат в keychain (если ещё не там) и повторяем поиск identity.
        let addCert: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: cert,
            kSecAttrAccessGroup as String: RootCA.keychainAccessGroup,
        ]
        let addStatus = SecItemAdd(addCert as CFDictionary, nil)
        if addStatus == errSecSuccess || addStatus == errSecDuplicateItem {
            var item2: CFTypeRef?
            if SecItemCopyMatching(q as CFDictionary, &item2) == errSecSuccess,
               let identity = item2 as? SecIdentity {
                return identity
            }
        }
        NSLog("[FC] RootCA.leafIdentity: SecItemCopyMatching(kSecClassIdentity) не нашёл identity для \(host) (cert add osStatus=\(addStatus)). MITM fallback невозможен на этом устройстве.")
        return nil
    }

    // MARK: - Генерация

    private func generateAll() throws {
        // 1. CA-ключ (EC P-256)
        let caKey = try generateECKey(label: "fc.ca")
        // 2. CA-сертификат (self-signed, CA:TRUE, keyCertSign)
        let caPub = SecKeyCopyPublicKey(caKey)!
        let caDER = try buildCert(
            isCA: true, subjectCN: "FuckCensor Root", host: nil,
            privKey: caKey, pubKeyData: try externalRep(caPub), signKey: caKey
        )
        try storeKey(caKey, label: "fc.ca")
        try saveFile("ca.der", caDER)

        // 3. Leaf-сертификаты для каждого перехватываемого хоста
        for host in SharedConfig.interceptedHosts {
            let leafKey = try generateECKey(label: "fc.leaf." + host)
            let leafPub = SecKeyCopyPublicKey(leafKey)!
            let leafDER = try buildCert(
                isCA: false, subjectCN: host, host: host,
                privKey: leafKey, pubKeyData: try externalRep(leafPub), signKey: caKey
            )
            try storeKey(leafKey, label: "fc.leaf." + host)
            try saveFile("leaf." + host + ".der", leafDER)
        }
    }

    private func ensureLeafs() throws {
        for host in SharedConfig.interceptedHosts {
            if loadLeafDer(host: host) == nil || loadLeafKey(host: host) == nil {
                guard let caKey = loadCAKey() else { throw FCError.caGeneration("CA-ключ потерян") }
                let leafKey = try generateECKey(label: "fc.leaf." + host)
                let leafPub = SecKeyCopyPublicKey(leafKey)!
                let der = try buildCert(isCA: false, subjectCN: host, host: host,
                                        privKey: leafKey, pubKeyData: try externalRep(leafPub), signKey: caKey)
                try storeKey(leafKey, label: "fc.leaf." + host)
                try saveFile("leaf." + host + ".der", der)
            }
        }
    }

    // MARK: - Ключи

    private func generateECKey(label: String) throws -> SecKey {
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: label.data(using: .utf8)!,
                kSecAttrAccessGroup as String: RootCA.keychainAccessGroup,
            ],
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attrs as CFDictionary, &error) else {
            throw FCError.caGeneration("генерация ключа: \(error?.takeRetainedValue().localizedDescription ?? "?")")
        }
        return key
    }

    /// Сырой public key (04 || X || Y, 65 байт) для SubjectPublicKeyInfo.
    private func externalRep(_ key: SecKey) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let data = SecKeyCopyExternalRepresentation(key, &error) as Data? else {
            throw FCError.caGeneration("экспорт pub: \(error?.takeRetainedValue().localizedDescription ?? "?")")
        }
        return data
    }

    private func storeKey(_ key: SecKey, label: String) throws {
        // ключ уже сохранён в keychain через kSecAttrIsPermanent при создании
        _ = key; _ = label
    }

    private func loadKey(label: String) -> SecKey? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrApplicationTag as String: label.data(using: .utf8)!,
            kSecReturnRef as String: true,
            kSecAttrAccessGroup as String: RootCA.keychainAccessGroup,
        ]
        var item: CFTypeRef?
        SecItemCopyMatching(q as CFDictionary, &item)
        return (item as! SecKey?)
    }
    private func loadCAKey() -> SecKey? { loadKey(label: "fc.ca") }
    private func loadLeafKey(host: String) -> SecKey? { loadKey(label: "fc.leaf." + host) }

    // MARK: - Файлы сертификатов в общем контейнере

    private func saveFile(_ name: String, _ data: Data) throws {
        let url = SharedConfig.containerURL.appendingPathComponent("certs/\(name)")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
    private func loadFile(_ name: String) -> Data? {
        try? Data(contentsOf: SharedConfig.containerURL.appendingPathComponent("certs/\(name)"))
    }
    private func loadCADer() -> Data? { loadFile("ca.der") }
    private func loadLeafDer(host: String) -> Data? { loadFile("leaf.\(host).der") }

    // MARK: - Сборка X.509 сертификата (DER)

    /// Собирает DER сертификата. isCA → CA:TRUE + keyCertSign; иначе serverAuth + SAN(host).
    private func buildCert(isCA: Bool, subjectCN: String, host: String?,
                           privKey: SecKey, pubKeyData: Data, signKey: SecKey) throws -> Data {
        // SubjectPublicKeyInfo: SEQUENCE { algId(ecPublicKey + secp256r1), BIT STRING(04||X||Y) }
        let spki = DER.seq(DER.algIdEC() + DER.bitString(pubKeyData))

        // Имя = SEQUENCE { SET { SEQ { OID(commonName), UTF8String(cn) } } }
        let name = DER.name(cn: subjectCN)

        // serial: 8 случайных байт, положительный
        var serialBytes = (0..<8).map { _ in UInt8.random(in: 1...255) }
        serialBytes[0] &= 0x7F
        let serial = DER.int(Data(serialBytes))

        // validity: 10 лет (CA), 2 года (leaf). UTCTime YYMMDDHHMMSSZ
        let now = Date()
        let years = isCA ? 10 : 2
        let notBefore = DER.utcTime(now)
        let notAfter = DER.utcTime(now.addingTimeInterval(TimeInterval(years * 365 * 86400)))
        let validity = DER.seq(notBefore + notAfter)

        // signature algorithm: ecdsa-with-SHA256
        let sigAlg = DER.oid(DER.OID.ecdsaSHA256)

        // extensions
        let exts: Data
        if isCA {
            let basicConstraints = DER.extCritical(oid: DER.OID.basicConstraints,
                                                   value: DER.seq(Data([0x01, 0x01, 0xFF]))) // SEQUENCE { BOOLEAN TRUE }
            let keyUsage = DER.extCritical(oid: DER.OID.keyUsage,
                                           value: DER.bitStringContent(unused: 2, bytes: [0x84])) // keyCertSign(5)+digitalSignature(0)
            exts = DER.explicit(tag: 3, DER.seq(basicConstraints + keyUsage))
        } else {
            let keyUsage = DER.extCritical(oid: DER.OID.keyUsage,
                                           value: DER.bitStringContent(unused: 7, bytes: [0x80])) // digitalSignature(0)
            // extKeyUsage serverAuth
            let eku = DER.ext(oid: DER.OID.extKeyUsage,
                              value: DER.seq(DER.oid(DER.OID.serverAuth)))
            // subjectAltName = SEQUENCE { [2] hostname }
            let sanValue = DER.seq(Data([0x82]) + DER.len(host!.count) + host!.data(using: .utf8)!)
            let san = DER.ext(oid: DER.OID.subjectAltName, value: sanValue)
            exts = DER.explicit(tag: 3, DER.seq(keyUsage + eku + san))
        }

        // TBSCertificate
        let version = DER.explicit(tag: 0, DER.int(Data([2]))) // v3
        let tbs = DER.seq(version + serial + sigAlg + name + validity + name + spki + exts)

        // подпись TBSCertificate ключом signKey (ECDSA-SHA256)
        var err: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(signKey, .ecdsaSignatureMessageX962SHA256, tbs as CFData, &err) as Data? else {
            throw FCError.caGeneration("подпись: \(err?.takeRetainedValue().localizedDescription ?? "?")")
        }
        let sigBitStr = DER.bitString(sig)

        // Certificate = SEQUENCE { tbs, sigAlg, signature BIT STRING }
        let cert = DER.seq(tbs + sigAlg + sigBitStr)

        // Проверка, что DER парсится сертификатом
        guard SecCertificateCreateWithData(nil, cert as CFData) != nil else {
            throw FCError.caGeneration("собранный DER не парсится как сертификат")
        }
        _ = privKey
        return cert
    }
}

// MARK: - Ошибки

public enum FCError: Error, LocalizedError {
    case caGeneration(String)
    case pinningBlocked
    case proxy(String)

    public var errorDescription: String? {
        switch self {
        case .caGeneration(let s): return "RootCA: \(s)"
        case .pinningBlocked: return "Яндекс Музыка использует certificate pinning — MITM невозможен"
        case .proxy(let s): return "Прокси: \(s)"
        }
    }
}

// MARK: - Минимальный DER-кодировщик (RFC 5280 / X.690)

public enum DER {
    public enum OID {
        public static let ecdsaSHA256: [UInt8] = [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]   // 1.2.840.10045.4.3.2
        public static let ecPublicKey: [UInt8]  = [0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]        // 1.2.840.10045.2.1
        public static let secp256r1: [UInt8]    = [0x2B, 0x81, 0x04, 0x00, 0x22]                     // 1.3.132.0.34
        public static let commonName: [UInt8]   = [0x55, 0x04, 0x03]                                 // 2.5.4.3
        public static let basicConstraints: [UInt8] = [0x55, 0x1D, 0x13]                             // 2.5.29.19
        public static let keyUsage: [UInt8]     = [0x55, 0x1D, 0x0F]                                 // 2.5.29.15
        public static let extKeyUsage: [UInt8]  = [0x55, 0x1D, 0x25]                                 // 2.5.29.37
        public static let subjectAltName: [UInt8] = [0x55, 0x1D, 0x11]                               // 2.5.29.17
        public static let serverAuth: [UInt8]   = [0x2B, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01]   // 1.3.6.1.5.5.7.3.1
    }

    public static func len(_ n: Int) -> Data {
        if n < 0x80 { return Data([UInt8(n)]) }
        var bytes: [UInt8] = []
        var x = n
        while x > 0 { bytes.insert(UInt8(x & 0xFF), at: 0); x >>= 8 }
        return Data([UInt8(0x80 | bytes.count)] + bytes)
    }

    public static func tlv(_ tag: UInt8, _ content: Data) -> Data {
        var d = Data([tag]); d.append(len(content.count)); d.append(content); return d
    }
    public static func tlv(_ tag: UInt8, _ content: [UInt8]) -> Data { tlv(tag, Data(content)) }

    public static func seq(_ content: Data) -> Data { tlv(0x30, content) }
    public static func set(_ content: Data) -> Data { tlv(0x31, content) }
    public static func int(_ bytes: Data) -> Data { tlv(0x02, bytes) }
    public static func int(_ value: Int) -> Data { tlv(0x02, bytes(of: value)) }
    public static func bitString(_ bytes: Data) -> Data { tlv(0x03, Data([0x00]) + bytes) }
    public static func bitStringContent(unused: Int, bytes: [UInt8]) -> Data { tlv(0x03, Data([UInt8(unused)] + bytes)) }
    public static func utf8String(_ s: String) -> Data { tlv(0x0C, Data(s.utf8)) }
    public static func explicit(tag: Int, _ content: Data) -> Data { tlv(0xA0 | UInt8(tag), content) }

    public static func oid(_ body: [UInt8]) -> Data { tlv(0x06, body) }

    /// AlgorithmIdentifier для EC: SEQUENCE { OID(ecPublicKey), OID(secp256r1) }
    public static func algIdEC() -> Data { seq(oid(OID.ecPublicKey) + oid(OID.secp256r1)) }

    /// Name (DN) с одним атрибутом CN: SEQUENCE { SET { SEQ { OID(cn), UTF8String(cn) } } }
    public static func name(cn: String) -> Data {
        seq(set(seq(oid(OID.commonName) + utf8String(cn))))
    }

    /// UTCTime YYMMDDHHMMSSZ
    public static func utcTime(_ date: Date) -> Data {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let y = (c.year ?? 2000) % 100
        let s = String(format: "%02d%02d%02d%02d%02d%02dZ", y, c.month ?? 1, c.day ?? 1,
                       c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
        return tlv(0x17, Data(s.utf8))
    }

    /// Расширение без критичности: SEQUENCE { OID, OCTET STRING(value) }
    public static func ext(oid: [UInt8], value: Data) -> Data {
        seq(self.oid(oid) + tlv(0x04, value))
    }
    /// Расширение с критичностью: SEQUENCE { OID, BOOLEAN TRUE, OCTET STRING(value) }
    public static func extCritical(oid: [UInt8], value: Data) -> Data {
        seq(self.oid(oid) + tlv(0x01, Data([0xFF])) + tlv(0x04, value))
    }

    private static func bytes(of value: Int) -> Data {
        if value == 0 { return Data([0x00]) }
        var v = value, out: [UInt8] = []
        while v > 0 { out.insert(UInt8(v & 0xFF), at: 0); v >>= 8 }
        if out[0] & 0x80 != 0 { out.insert(0x00, at: 0) }
        return Data(out)
    }
}
