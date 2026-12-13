# ARCHITECTURE — FuckCensor iOS

## Поток данных

```
                       ┌─────────────────────────── FuckCensor (контейнер-приложение) ───────────────────────────┐
                       │  SwiftUI UI: тумблер прокси, статус базы, экспорт CA, кэш, история                        │
                       │  VPNManager ── NETunnelProviderManager ── конфигурация туннеля                          │
                       │  EngineProvider.shared ── SubstitutionEngine + FkCensorDataClient (кэш list_v2.json)    │
                       └───────────────────────────────────────────┬─────────────────────────────────────────────┘
                                                                     │ App Group (файлы + UserDefaults + keychain)
                       ┌─────────────────────────────── FuckCensorProxy (Network Extension) ───────────────────────┐
                       │  PacketTunnelProvider (NEAppProxyProvider)                                                │
                       │    handleNewFlow: api.music.yandex.net:443 → ProxyServer; остальное → PlainPipe           │
                       │  ProxyServer (NWListener, TLS = leaf из CertAuthority)                                     │
                       │    terminирует TLS → HTTPParser → YandexMusicInterceptor.plan(for:) ─┐                     │
                       └──────────────────────────────────────────────────────────────────────│───────────────────┘
                                                                                                 ▼
   ┌──────────────────────────────────────────────── YandexMusicInterceptor ─────────────────────────────────────────┐
   │  .respondLocally:                                                                                  │
   │    • GET /audio/<key>      → AudioCache раздаёт локальный файл (офлайн-воспроизведение)            │
   │    • tracks/{id}/lyrics    → MetadataSubstitutor.lyricsResponse (текст из базы, data:-URL)         │
   │  .forwardThen (проброс к api.music.yandex.net:443, ALPN http/1.1, затем transform):                │
   │    • file-info маршрут      → AudioSubstitutor → engine.substituteFileInfo + AudioCache.preload    │
   │    • JSON-ответ API         → MetadataSubstitutor → engine.processApiResponse (подмена метаданных) │
   │    • прочее                 → passthrough                                                          │
   └────────────────────────────────────────────────────────────────────────────────────────────────────┘
```

## Соответствие inject.js → Swift

| inject.js | Swift | Смысл |
|---|---|---|
| `parseListV2` (206–257) | `SubstitutionEngine.update` | разбор list_v2.json в карту замен + мета |
| `getReplacementUrl` (463) | `SubstitutionEngine.replacementUrl` | приоритет: свой файл → база |
| `processApi` + `walk` (568–814) | `SubstitutionEngine.processApiResponse` / `walk` | подмена метаданных в JSON |
| `applyTrack/Album/Artist` (591–788) | те же | оживление удалённых, обложки, дисклеймеры |
| `lyricsResponse` (869–912) | `MetadataSubstitutor.lyricsResponse` | тексты из базы как data:-URL |
| хук `file-info` + `makeDownloadInfo` (4061–4075, 4139–4196) | `AudioSubstitutor` / `engine.substituteFileInfo` | подмена `downloadInfo` на URL без цензуры |
| `__fkcEvents` / `noteReplaced` (472–490) | `HistoryStore.append` | лог замен |
| `preloaded` (4097–4102) | `AudioCache.preload` | предзагрузка следующих треков |
| SYNC_MS = 10 мин | `FkCensorDataClient.syncInterval` | период обновления базы |

## Модули и ответственность

- **FuckCensorCore** (общий исходник, не framework) — чистая логика подмены + работа с
  данными. Не зависит от NetworkExtension/UI: тестируется отдельно.
- **FuckCensorProxy** (App Extension) — только HTTP/TLS-обвязка: перехват потоков,
  терминирование TLS, разбор HTTP, маршрутизация к Core.
- **FuckCensor** (app) — UI, конфигурация туннеля, экспорт CA, управление кэшем.

## Сертификаты (два пути)

1. **Основной — OpenSSL (build-time):** `Scripts/generate-ca.sh` генерирует CA + leaf,
   встраиваются в bundle обоих таргетов. `CertAuthority` грузит `leaf.der` + `leaf-key.der`
   (SEC1 DER) → `SecCertificate` + `SecKeyCreateWithData` → `sec_identity_t` для NWListener.
   `ca.pem`/`ca.der` — для установки и доверия на устройстве.
2. **Fallback — runtime (RootCA.swift):** если bundle-сертификатов нет, CA генерируется
   на устройстве (EC P-256 + ручная DER-сборка, подпись `SecKeyCreateSignature`). Менее
   надёжный путь (слепой ASN.1), но приложение работает даже без build-step.

## Отладка (точки вероятных правок — не гонялись на устройстве)

- **Cert-pinning.** Если `ProxyServer` ловит TLS-handshake error (`.tls(osStatus)`), он
  помечает `SharedConfig.keyPinningBlocked = true`. UI это покажет. Если пиннинг сработал —
  B мёртв на этом устройстве → вариант A/C.
- **`SecKeyCreateWithData` (CertAuthority).** Принимает SEC1 DER (`openssl ec -outform DER`).
  Если на твоём iOS вернёт nil — проверь, что `leaf-key.der` действительно SEC1
  (`openssl ec -in Certs/leaf-key.der -inform DER -noout -text`), и что атрибуты
  `kSecAttrKeyTypeECSECPrimeRandom`/`kSecAttrKeyClassPrivate`/`256` стоят. Запасной путь —
  RootCA (runtime), он ключи не импортирует, а генерирует.
- **`PacketTunnelProvider` API.** `readWithCompletionHandler` / `write(_:withCompletionHandler:)`
  и `remoteEndpoint: NWEndpoint` стабильны. Если в твоём SDK `remoteEndpoint` —
  `NWHostEndpoint`, замени `hostString`/`portInt` на `endpoint.hostname` / `Int(endpoint.port)`.
- **HTTP/2.** Upstream-соединение форсирует ALPN `http/1.1`. Если Яндекс упорно отдаёт
  HTTP/2 — ответы не распарсятся (HTTPParser только 1.1). Проверь заголовок ответа в логе.
- **Chunked.** `decodeChunked` ищет `0\r\n\r\n`. Если тело режется по границе чанка —
  увеличивай буфер чтения или жди полного EOF (lenient-парсинг уже есть).
- **App Group.** Если `DataStoreManager.appGroupOK == false` — entitlement `application-groups`
  не совпал в обоих таргетах, или App Group не зарегистрирован в Member Center.
  Кэш базы и история живут в нём; без него расширение работает на пустой базе.
- **per-app vs all-traffic.** Туннель захватывает весь трафик, провайдер фильтрует внутри
  (MITM только `api.music.yandex.net:443`, остальное — plain pipe). На sideload без MDM это
  надёжнее per-app rules. Строго per-app нужен MDM-профиль с `NEAppRule` для
  `ru.yandex.mobile.music`.

## Границы

- Подмена аудио работает только для треков, которые есть в базе `FkCensorData`. Трека нет в
  базе → играет зацензуренная версия как обычно.
- `api.music.yandex.net` должен быть HTTPS (это так). Если Яндекс введёт новый хост для
  метаданных — добавь его в `SharedConfig.interceptedHosts` и перегенерируй leaf
  (`FUCKCENSOR_HOST=... bash Scripts/generate-ca.sh --force`).
