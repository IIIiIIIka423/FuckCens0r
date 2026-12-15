#!/usr/bin/env bash
# Scripts/generate-ca.sh
# FuckCensor — генерация корневого CA и leaf-сертификата для api.music.yandex.net.
#
# На десктопе F_ckCensor подменяет ответы внутри процесса клиента. На iOS клиента патчить
# нельзя, поэтому локальный прокси терминирует TLS своим сертификатом: устройство должно
# доверять нашему CA, а leaf-сертификат для api.music.yandex.net — быть подписан этим CA.
#
# Сертификаты генерируются OpenSSL (надёжнее, чем собирать DER руками в Swift) один раз
# и встраиваются в bundle приложения и Network Extension как ресурсы. Каждый, кто собирает
# приложение сам, получает свой уникальный CA — доверие настраивается только на его устройстве.
#
# Запуск:  bash Scripts/generate-ca.sh            # создаёт, только если certs отсутствуют
#          bash Scripts/generate-ca.sh --force    # перегенерировать (сбросит доверие на устройстве)
#
# В XcodeGen этот скрипт подключён как build-phase (см. project.yml) — certs всегда на месте.
#
# Совместимость: на macOS /usr/bin/openssl — это LibreSSL, который НЕ поддерживает флаг
# -addext (появился только в OpenSSL 1.1.1+). Поэтому расширения CA задаём через config-файл
# (классический синтаксис [req] x509_extensions — работает и на LibreSSL, и на GNU OpenSSL),
# и предпочитаем Homebrew openssl@3, если он установлен. На Linux — обычный openssl.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CERTS_DIR="$ROOT_DIR/Certs"
HOST="${FUCKCENSOR_HOST:-api.music.yandex.net}"
LEAF_DAYS=825        # iOS требует ≤825 дней для leaf-сертификатов (с iOS 13)
CA_DAYS=3650

FORCE=0
[[ "${1:-}" == "--force" ]] && FORCE=1

# Выбираем openssl: на macOS предпочитаем Homebrew openssl@3 (GNU), иначе /usr/bin/openssl
# (LibreSSL) — флаги ниже портабельны для обоих. На Linux просто `openssl`.
OPENSSL="openssl"
for _p in /opt/homebrew/opt/openssl@3/bin/openssl \
          /usr/local/opt/openssl@3/bin/openssl \
          /opt/homebrew/opt/openssl@1.1/bin/openssl \
          /usr/local/opt/openssl@1.1/bin/openssl; do
  if [ -x "$_p" ]; then OPENSSL="$_p"; break; fi
done

mkdir -p "$CERTS_DIR"
cd "$CERTS_DIR"

# Не перегенерируем, если уже есть — иначе каждый билд сбрасывает доверие CA на устройстве.
if [[ $FORCE -eq 0 && -f ca.pem && -f leaf.der && -f leaf.p12 ]]; then
  echo "[generate-ca] сертификаты уже есть в $CERTS_DIR (используй --force для перегенерации)"
  exit 0
fi

echo "[generate-ca] openssl: $($OPENSSL version 2>&1)"
echo "[generate-ca] генерирую CA и leaf для '$HOST' в $CERTS_DIR"

# --- CA: P-256 ключ + self-signed cert (CA:TRUE, keyCertSign) ---
"$OPENSSL" ecparam -name prime256v1 -genkey -noout -out ca.key

# Расширения CA через config-файл (НЕ -addext — его нет в LibreSSL на macOS-раннере).
# Синтаксис [req] x509_extensions + [v3_ca] работает и на LibreSSL, и на GNU OpenSSL.
CA_CFG="$(mktemp)"
cat > "$CA_CFG" <<EOF
[req]
distinguished_name = req_dn
x509_extensions = v3_ca
prompt = no
[req_dn]
CN = FuckCensor Root
[v3_ca]
basicConstraints = critical, CA:TRUE
keyUsage = critical, keyCertSign, digitalSignature
EOF
"$OPENSSL" req -new -x509 -key ca.key -days "$CA_DAYS" -out ca.pem -sha256 -config "$CA_CFG"
rm -f "$CA_CFG"
"$OPENSSL" x509 -in ca.pem -outform DER -out ca.der

# --- Leaf: P-256 ключ + CSR + cert, подписанный CA (SAN, EKU serverAuth) ---
"$OPENSSL" ecparam -name prime256v1 -genkey -noout -out leaf.key
"$OPENSSL" req -new -key leaf.key -out leaf.csr -subj "/CN=$HOST"

# Расширения leaf через extfile (плоский формат в default-секции — читается без -extensions).
EXT_FILE="$(mktemp)"
cat > "$EXT_FILE" <<EOF
subjectAltName=DNS:$HOST
extendedKeyUsage=serverAuth
keyUsage=critical,digitalSignature
EOF

"$OPENSSL" x509 -req -in leaf.csr -CA ca.pem -CAkey ca.key -CAcreateserial \
  -out leaf.pem -days "$LEAF_DAYS" -sha256 -extfile "$EXT_FILE"
"$OPENSSL" x509 -in leaf.pem -outform DER -out leaf.der

# Приватный ключ leaf в SEC1 DER — для отладки/инспекции (на iOS больше не используется:
# CertAuthority берёт SecIdentity из leaf.p12 через SecPKCS12Import).
"$OPENSSL" ec -in leaf.key -outform DER -out leaf-key.der 2>/dev/null || true

# --- leaf.p12: cert + приватный ключ в одном PKCS#12-контейнере ---
# На iOS SecIdentityCreateWithCertificate недоступен (macOS-only), а связать in-memory
# cert+key в SecIdentity иначе нельзя. SecPKCS12Import (iOS 5.0+) принимает .p12 и сам
# кладёт ключ в keychain + возвращает готовый SecIdentity. Passphrase фиксированная —
# см. CertAuthority.leafP12Passphrase (приватность обеспечивает sandbox/keychain, не пароль).
LEAF_P12_PASS="fcensor-leaf-bundle"
"$OPENSSL" pkcs12 -export \
  -inkey leaf.key -in leaf.pem -out leaf.p12 \
  -name "$HOST" -passout "pass:$LEAF_P12_PASS"

rm -f leaf.csr
rm -f "$EXT_FILE"

# --- Проверка: leaf подписан нашим CA и валиден ---
echo ""
echo "[generate-ca] CA:"
"$OPENSSL" x509 -in ca.pem -noout -subject -issuer -dates
echo ""
echo "[generate-ca] Leaf:"
"$OPENSSL" x509 -in leaf.pem -noout -subject -issuer -dates -ext subjectAltName,extendedKeyUsage 2>/dev/null || \
  "$OPENSSL" x509 -in leaf.pem -noout -subject -issuer -dates
echo ""
if "$OPENSSL" verify -CAfile ca.pem leaf.pem >/dev/null 2>&1; then
  echo "[generate-ca] ✓ openssl verify: leaf валиден и подписан нашим CA"
else
  echo "[generate-ca] ✗ openssl verify НЕ прошёл — проверь ca.pem/leaf.pem" >&2
  exit 1
fi
echo ""
echo "[generate-ca] готово. Файлы:"
ls -1 "$CERTS_DIR" | grep -E 'ca\.(pem|der|key)|leaf\.(pem|der|key|p12|srl)|leaf-key\.der' || true
echo ""
echo "⚠️  ca.pem — этот файл пользователь устанавливает на устройство и включает доверие"
echo "   (Настройки → Основные → об устройстве → доверие сертификатов). См. README.md."
