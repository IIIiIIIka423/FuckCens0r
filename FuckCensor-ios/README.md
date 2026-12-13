# FuckCensor — iOS (вариант B: локальный VPN + MITM-прокси)

Порт подмены цензуры Яндекс Музыки на iOS. На десктопе/Android `F_ckCensor` вшивает JS в
процесс клиента и подменяет ответы **изнутри**. На iOS клиента патчить нельзя (песочница +
подпись кода), поэтому тот же обход JSON и та же подмена `downloadInfo` делает **локальный
прокси на уровне HTTPS-трафика**: Network Extension терминирует TLS своим сертификатом для
`api.music.yandex.net` и прогоняет ответы через движок подмены (точный порт логики из
`assets/inject.js`).

**Для пользователя это per-app VPN с тумблером.** В контейнерном приложении — большая
кнопка вкл/выкл: включил → FuckCensor подменяет цензуру в Яндекс Музыке; выключил → Яндекс
Музыка работает как обычно, ничего не трогается. Без MDM per-app-rules на личном устройстве
не работают, поэтому туннель захватывает весь трафик устройства, а провайдер фильтрует сам:
MITM применяется **только** к `api.music.yandex.net:443`, весь остальной трафик (другие хосты
ЯМ, аудио-CDN, другие приложения) проходит через расширение нетронутым (plain-pipe).

Это вторая, улучшенная редакция: CA генерируется **OpenSSL** (проверено, не слепой DER),
проект описан **XcodeGen `project.yml`** (`.xcodeproj` создаётся одной командой), добавлены
**локальный кэш аудио** и разделённые интерсепторы.

## Что в папке

```
FuckCensor-ios/
├── README.md                     этот файл
├── ARCHITECTURE.md               потоки данных, модули, риски, точки отладки
├── BUILD.md                      полный гайд: путь «без Mac» (GitHub Actions) + путь «на Mac»
├── build.sh                      одной командой: sed yourname → xcodegen → open (запускать на Mac)
├── .github/workflows/build.yml   CI: macOS-runner собирает .ipa без Mac (Actions → Run workflow)
├── project.yml                   XcodeGen → FuckCensor.xcodeproj одной командой
├── Scripts/generate-ca.sh        OpenSSL-генерация CA + leaf (проверена здесь)
├── Certs/                        ca.pem, ca.der, leaf.pem, leaf.der, leaf-key.der (генерируется)
├── FuckCensorCore/               общий исходник обоих таргетов (не framework)
│   ├── Models.swift                 модели list_v2.json + AnyCodable
│   ├── SubstitutionEngine.swift     порт parseListV2 / processApi / applyTrack / lyrics
│   ├── FkCensorDataClient.swift     загрузка + кэш list_v2.json с GitHub (10 мин)
│   ├── AudioCache.swift             локальный кэш аудио-замен (LRU, 512 МБ)
│   ├── CertAuthority.swift          загрузка openssl-сертификатов из bundle (+ fallback)
│   ├── RootCA.swift                 runtime-генерация CA (fallback, если bundle пуст)
│   ├── AudioSubstitutor.swift       подмена file-info (downloadInfo → URL без цензуры)
│   ├── MetadataSubstitutor.swift    подмена метаданных + тексты песен
│   └── SharedConfig.swift           App Group, общее состояние, история замен
├── FuckCensorProxy/              Network Extension (App Proxy)
│   ├── PacketTunnelProvider.swift   NEAppProxyProvider: роутинг потоков (MITM vs plain)
│   ├── ProxyServer.swift            NWListener с TLS + HTTP-relay + детектор пиннинга
│   ├── YandexMusicInterceptor.swift маршрутизация: lyrics / file-info / metadata / кэш
│   ├── HTTPParser.swift             HTTP/1.1 парсер/сериализатор (Content-Length + chunked)
│   ├── Info.plist
│   └── Proxy.entitlements
├── FuckCensor/                   контейнер-приложение (SwiftUI)
│   ├── FuckCensorApp.swift          точка входа + onOpenURL (deep-link fc://toggle) + scenePhase
│   ├── ContentView.swift            hero-тумблер, экспорт CA, диагностика, кэш, история
│   ├── VPNManager.swift             NETunnelProviderManager + handle(url:) + Live Activity (start/end/update)
│   ├── DataStoreManager.swift       экспорт CA, App Group, кэш аудио
│   ├── Info.plist                   (+ URL scheme fc://, NSSupportsLiveActivities)
│   └── App.entitlements
└── FuckCensorWidget/             виджет-тумблер + Live Activity
    ├── FuckCensorWidget.swift       Widget (small/medium) + TimelineProvider + view + bundle
    ├── FuckCensorLiveActivity.swift Live Activity: экран блокировки + Dynamic Island (iOS 16.1+)
    ├── FCActivityAttributes.swift   shared: атрибуты Live Activity (контейнер + виджет)
    ├── ToggleFCIntent.swift         AppIntent: переключает туннель прямо с рабочего стола (iOS 17+)
    ├── FCTunnelController.swift     общий доступ к NETunnelProviderManager + App Group + история
    ├── Info.plist
    └── Widget.entitlements
```

## Сборка

### Путь A — без Mac (GitHub Actions, бесплатно)

Проект содержит `.github/workflows/build.yml`. Залей его в публичный GitHub-репо,
**Actions → «build-ios» → Run workflow** (впиши свой ник). macOS-runner сам поставит
xcodegen, заменит `yourname`, сгенерирует `.xcodeproj` и соберёт **неподписанный** `.ipa`.

Скачай артефакт `FuckCensor-unsigned-ipa` → подпиши своим Apple ID через
[Sideloadly](https://sideloadly.io/) на Windows (или AltStore) → установи на устройство
по USB. Mac не нужен нигде. Подробно: `BUILD.md` → «Путь 1».

### Путь B — на Mac (если есть)

```bash
brew install xcodegen                # один раз (на Mac)
cd FuckCensor-ios
./build.sh <твой-ник>                # sed yourname → xcodegen generate → open в Xcode
```

Дальше в Xcode (см. `BUILD.md` → «Путь 2»): один Team во всех трёх таргетах
(FuckCensor, FuckCensorProxy, FuckCensorWidget), App Group включена, plug-in устройство → ⌘R.
В приложении: «Установить и включить» → экспорт CA → доверие FuckCensor Root.

> В Linux-песочнице (где написан этот код) нет swift/xcodebuild/xcodegen — `.ipa` тут
> не компилируется. Все проверки статические (скобки, plist/entitlements, YAML, импорты,
> кросс-символы). См. «Статус сборки» ниже.

## ⚠️ Три жёстких ограничения

1. **Платный Apple Developer ($99/год).** Network Extensions требуют entitlement
   `com.apple.developer.networking.networkextension` — только платным аккаунтам. Бесплатно
   не собрать.
2. **Корневой CA ставится вручную.** Прокси терминирует TLS своим сертификатом — устройство
   должно доверять CA. В приложении: «Корневой сертификат → Экспортировать CA (.cer)» →
   установить профиль → **включить доверие** (Настройки → Основные → об устройстве → доверие
   сертификатов → FuckCensor Root). Без доверия MITM не работает.
3. **Cert-pinning может всё убить.** Если Яндекс Музыка пинит сертификат
   `api.music.yandex.net`, она отвергнёт наш MITM. В приложение встроена диагностика: при
   срабатывании пиннинга экран покажет «⚠️ Cert-pinning» → тогда вариант A (пересборка IPA)
   или C (отдельный плеер). **Проверь пиннинг первым делом после установки.**

## Запуск

1. FuckCensor → «Установить и включить» (один раз, hero-кнопка наверху).
2. Открой Яндекс Музыку, включи зацензуренный трек — играет без запикивания, удалённые
   треки появляются в альбомах.
3. В FuckCensor → «Последние замены» — что подменилось; «Кэш аудио» — размер локального кэша.
4. Добавь виджет «FuckCensor» на главный экран — переключай тумблер не открывая приложение.

## Виджет на главный экран

Тумблер вынесен отдельным виджетом, чтобы включать/выключать перехват прямо с рабочего стола.

- **iOS 17+**: интерактивная кнопка (`Button(intent: ToggleFCIntent())`) — переключает туннель
  одним тапом, **без открытия приложения**. Виджет сам перерисовывается (через
  `WidgetCenter.reloadTimelines`) и сразу показывает новый статус.
- **iOS 16**: виджет не интерактивен — весь виджет обёрнут в `Link(destination: fc://toggle)`:
  тап открывает приложение, оно вызывает `VPNManager.handle(url:)` и переключает тунблер.

**Что показывает виджет:**
- **малый (`.systemSmall`):** статус (зелёная «power.circle.fill» = включён) + счётчик замен;
- **средний (`.systemMedium`):** то же + мини-история последних 3 замен (название/исполнитель),
  читается из `history.json` в App Group (тот же файл, что пишет `HistoryStore`).

«не настроен», если конфиг VPN ещё не установлен.

**Первый запуск:** настрой туннель в приложении (`Установить и включить` + доверие CA) —
после этого виджет корректно читает статус и переключает. Виджет использует тот же
`NETunnelProviderManager` (один team + App Group), что и приложение, и тот же
`group.ru.yourname.fuckcensor` для счётчика замен.

> ⚠️ `startVPNTunnel()` из процесса виджета может быть ограничен системой. Если на iOS 17
> кнопка не переключает — виджет сам откроет приложение по `fc://toggle` (deep-link), и
> переключение выполнит контейнер. Регистрация URL-схемы `fc://` уже в `Info.plist`.

## Live Activity и Dynamic Island

Пока туннель включён, висит индикатор перехвата — на экране блокировки и в Dynamic Island
(iOS 16.1+). Старт/стоп идёт автоматически по статусу туннеля: `VPNManager.syncLiveActivity`
вызывается из `statusUpdateHandler` — `.connected` запускает активность, `.disconnected`/`.invalid`
её завершает. Счётчик замен обновляется при возврате приложения из фона (`updateLiveActivity`).

- **Экран блокировки:** «FuckCensor — Перехват активен» + счётчик замен.
- **Dynamic Island (compact):** слева зелёная `power.circle.fill`, справа счётчик.
- **Expanded / minimal:** полный текст «Перехват активен — действует на Яндекс Музыку».

Модель `FCActivityAttributes` (shared: контейнер + виджет) лежит в
`FuckCensorWidget/FCActivityAttributes.swift`; презентация — в `FuckCensorLiveActivity.swift`;
контейнер держит `NSSupportsLiveActivities = true` в `Info.plist`. ActivityKit не требует
отдельного entitlement — только этот ключ и `com.apple.developer.livestreaming` НЕ нужен
(это не broadcast; ActivityKit доступен всем приложениям с iOS 16.1+).

## Статус сборки

- **Статическая проверка целостности пройдена** (в песочнице нет Xcode — компилировать
  нельзя, поэтому проверено статически): баланс скобок 22 Swift-файлов, валидность 6
  plist/entitlements, YAML `project.yml` (3 таргета), импорты фреймворков, разрешимость
  всех кросс-таргетных символов. **Найдены и устранены 3 compile-бага:** `ContentView`
  без `import NetworkExtension` (`NEVPNStatus`); `VPNManager` и `DataStoreManager` без
  `import Combine` (`ObservableObject`/`@Published`); `SubstitutionEngine.postProcessMeta`
  вызывался, но не был определён (compile-blocker). `build.sh` + `BUILD.md` — готовый
  путь сборки на Mac (`./build.sh <ник>` → xcodegen → Xcode).
- **Логика подмены** (`SubstitutionEngine`, `AudioSubstitutor`, `MetadataSubstitutor`) — точный
  порт `inject.js`. **Верифицирована на реальной базе** `list_v2.json` из GitHub: точный
  Python-порт `parseListV2` + `postProcessMeta` + `applyTrack` + `substituteFileInfo`
  построил 3306 замен из 2337 треков; `applyTrack` открыл доступ / очистил storageDir /
  снял RKN-дисклеймер (3/3); `substituteFileInfo` подставил корректный URL, снял `key`,
  выставил `bitrate=320`/`transport=raw` (single + batch). Отчёт:
  `download/FuckCensor_engine_verification.docx`.
- **`postProcessMeta` реализован** — ранее вызывался, но не был определён (compile-blocker,
  найден при верификации). Теперь это точный порт `inject.js` 263–305: trackArtists для
  альбомов без исполнителей, insertions по `insertionIndex`, `trackAlbums` + перенос coverUri.
- **CA-генерация** (`generate-ca.sh`) — **проверена здесь**: `openssl verify` подтверждает
  цепочку, leaf имеет SAN `DNS:api.music.yandex.net` + EKU `serverAuth`, ключ в SEC1 DER.
- **XcodeGen `project.yml`** — валидный YAML, описывает три таргета: приложение, Network
  Extension и Widget Extension (проверь `xcodegen generate` на Mac).
- **Прокси-обвязка** (`PacketTunnelProvider`, `ProxyServer`, `YandexMusicInterceptor`) —
  реальный Swift, **не гонялся на устройстве** (тут Linux без Xcode). Точки вероятных правок
  перечислены в ARCHITECTURE.md → «Отладка».
- **Виджет** (`FuckCensorWidget`) — малый + средний (мини-история замен), реальный Swift
  (WidgetKit + AppIntents), iOS 16/17 branches через `#available`. **Не гонялся на устройстве**.
- **Live Activity** (`FuckCensorLiveActivity` + `FCActivityAttributes`) — экран блокировки +
  Dynamic Island, iOS 16.1+, реальный Swift (ActivityKit). **Не гонялся на устройстве**.
- Риск: `startVPNTunnel()` из процесса виджета может быть ограничен системой — fallback
  `fc://toggle` открывает приложение.

## Дисклеймер

Порт открытый, образовательный. Не даёт пользоваться Яндекс Музыкой без подписки Плюс —
подменяет уже доступное тебе аудио на версию без цензуры из базы FkCensorData. Жалоба на
попадание произведения в базу — через [fcensor-data.github.io](https://fcensor-data.github.io/).
