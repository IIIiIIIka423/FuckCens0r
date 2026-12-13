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

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CERTS_DIR="$ROOT_DIR/Certs"
HOST="${FUCKCENSOR_HOST:-api.music.yandex.net}"
LEAF_DAYS=825        # iOS требует ≤825 дней для leaf-сертификатов (с iOS 13)
CA_DAYS=3650

FORCE=0
[[ "${1:-}" == "--force" ]] && FORCE=1

mkdir -p "$CERTS_DIR"
cd "$CERTS_DIR"

# Не перегенерируем, если уже есть — иначе каждый билд сбрасывает доверие CA на устройстве.
if [[ $FORCE -eq 0 && -f ca.pem && -f leaf.der && -f leaf-key.der ]]; then
  echo "[generate-ca] сертификаты уже есть в $CERTS_DIR (используй --force для перегенерации)"
  exit 0
fi

echo "[generate-ca] генерирую CA и leaf для '$HOST' в $CERTS_DIR"

# --- CA: P-256 ключ + self-signed cert (CA:TRUE, keyCertSign) ---
openssl ecparam -name prime256v1 -genkey -noout -out ca.key
openssl req -new -x509 -key ca.key -days "$CA_DAYS" -out ca.pem -sha256 \
  -subj "/CN=FuckCensor Root" \
  -addext "basicConstraints=critical,CA:TRUE" \
  -addext "keyUsage=critical,keyCertSign,digitalSignature"
openssl x509 -in ca.pem -outform DER -out ca.der

# --- Leaf: P-256 ключ + CSR + cert, подписанный CA (SAN, EKU serverAuth) ---
openssl ecparam -name prime256v1 -genkey -noout -out leaf.key
openssl req -new -key leaf.key -out leaf.csr -subj "/CN=$HOST"

EXT_FILE="$(mktemp)"
cat > "$EXT_FILE" <<EOF
subjectAltName=DNS:$HOST
extendedKeyUsage=serverAuth
keyUsage=critical,digitalSignature
EOF

openssl x509 -req -in leaf.csr -CA ca.pem -CAkey ca.key -CAcreateserial \
  -out leaf.pem -days "$LEAF_DAYS" -sha256 -extfile "$EXT_FILE"
openssl x509 -in leaf.pem -outform DER -out leaf.der

# Приватный ключ leaf в SEC1 DER — для SecKeyCreateWithData(kSecAttrKeyTypeECSECPrimeRandom,
# kSecAttrKeyClassPrivate). Это формат, который отдаёт SecKeyCopyExternalRepresentation.
openssl ec -in leaf.key -outform DER -out leaf-key.der 2>/dev/null

rm -f leaf.csr
rm -f "$EXT_FILE"

# --- Проверка ---
echo ""
echo "[generate-ca] CA:"
openssl x509 -in ca.pem -noout -subject -issuer -dates
echo ""
echo "[generate-ca] Leaf:"
openssl x509 -in leaf.pem -noout -subject -issuer -dates -ext subjectAltName,extendedKeyUsage
echo ""
echo "[generate-ca] готово. Файлы:"
ls -1 "$CERTS_DIR" | grep -E 'ca\.(pem|der|key)|leaf\.(pem|der|key|srl)|leaf-key\.der' || true
echo ""
echo "⚠️  ca.pem — этот файл пользователь устанавливает на устройство и включает доверие"
echo "   (Настройки → Основные → об устройстве → доверие сертификатов). См. README.md."
