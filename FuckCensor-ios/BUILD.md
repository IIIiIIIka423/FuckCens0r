# Сборка FuckCensor (вариант B: Network Extension + MITM)

> ⚠️ Проект собран и статически проверен в Linux-песочнице **без Xcode** — `.ipa` тут
> физически не скомпилировать (нет swift/xcodebuild/xcodegen). Все проверки статические:
> баланс скобок, plist/entitlements, YAML, импорты фреймворков, разрешимость кросс-символов.
> Реальная сборка — либо в GitHub Actions (без Mac), либо на Mac.

## Путь 1. Без Mac — сборка в GitHub Actions (бесплатно)

GitHub Actions поднимает macOS-runner (Xcode 15), генерирует `.xcodeproj` через XcodeGen
и собирает **неподписанный** `.ipa`. Скачиваешь артефакт, подписываешь своим Apple ID
через Sideloadly/AltStore на **любом Windows/Linux** — Mac не нужен нигде.

1. Залей проект в публичный GitHub-репозиторий (`.github/workflows/build.yml` уже внутри).
2. На GitHub: вкладка **Actions** → workflow **«build-ios»** → **Run workflow** →
   впиши свой ник (замена `yourname`; по умолчанию `fuckcensor`).
3. ~10–15 минут. В成功-ном прогоне появятся два артефакта:
   - **`FuckCensor-unsigned-ipa`** — `FuckCensor-unsigned.ipa` + дампы entitlements.
   - `build-log-*` — полный лог (если упало — смотри `build.log`).
4. Скачай `FuckCensor-unsigned.ipa`.
5. **Подпись + установка на устройство (без Mac):**
   - **Windows:** [Sideloadly](https://sideloadly.io/) (бесплатно) + твой Apple ID.
     Открой `.ipa`, впиши Apple ID, Sideloadly сам подпишет 7-дневным сертификатом и
     поставит на подключённое устройство по USB. Аналог — AltStore + AltServer (Windows).
   - **Linux:** `ideviceinstaller`/`Zadig` — сложнее; проще виртуалка/знакомый с Windows.
   - **Бесплатный Apple ID** → 7 дней, потом переподпись; **3 приложения максимум**.
6. На устройстве: Настройки → Профиль разработчика → доверяй. Дальше — шаг 5 из «Путь 2»
   (установка/доверие CA, проверка).

> ⚠️ **Network Extension entitlement + бесплатный Apple ID:** entitlement
> `com.apple.developer.networking.networkextension` может быть **отклонён** при подписи
> 7-дневным сертификатом (App ID без capabilities). Если Sideloadly выдаст ошибку
> подписи расширения — это ограничение Apple. Гарантированно работает только **платный**
> Apple Developer Program ($99/год): тогда в workflow можно добавить экспорт подписанного
> `.ipa` через `xcodebuild exportArchive` с provision-профилями (см. комментарии в `build.yml`).
> Это не обходится ни на Mac, ни в CI.

## Путь 2. На Mac (если есть)

### Что нужно

- macOS 13+ и **Xcode 15+** (Swift 5.9+, iOS 17 SDK).
- iOS-устройство **16.1+** (симулятор НЕ подойдет — Network Extension и MITM TLS требуют устройства).
- Apple ID (бесплатного аккаунта хватит для sideload на своё устройство).

## Шаг 1. Подставь свой ник

Bundle id, App Group и keychain-access-group содержат `yourname` как плейсхолдер. Один раз:

```bash
cd FuckCensor-ios
./build.sh <твой-ник>          # заменит yourname → <твой-ник> во всех файлах + xcodegen + open
```

Или вручную:

```bash
sed -i '' 's/yourname/<твой-ник>/g' project.yml \
    FuckCensorCore/SharedConfig.swift FuckCensor/VPNManager.swift \
    FuckCensor/Info.plist FuckCensor/App.entitlements \
    FuckCensorProxy/Proxy.entitlements \
    FuckCensorWidget/FCTunnelController.swift FuckCensorWidget/Widget.entitlements
```

После этого: bundle id `ru.<ник>.fuckcensor` (+ `.proxy`, + `.widget`),
App Group `group.ru.<ник>.fuckcensor`.

## Шаг 2. Сгенерируй проект

```bash
brew install xcodegen        # один раз
xcodegen generate            # → FuckCensor.xcodeproj
open FuckCensor.xcodeproj
```

## Шаг 3. Signing & Capabilities (критично)

В Xcode выбери **все три таргета** по очереди → вкладка *Signing & Capabilities*:

| Таргет | Bundle id | Capabilities |
| --- | --- | --- |
| FuckCensor | `ru.<ник>.fuckcensor` | App Group, Network Extensions |
| FuckCensorProxy | `ru.<ник>.fuckcensor.proxy` | App Group, Network Extensions (packet-tunnel-provider) |
| FuckCensorWidget | `ru.<ник>.fuckcensor.widget` | App Group, Network Extensions |

- **Team** — один и тот же во всех трёх таргетах. Это обязательно: App Group и
  `keychain-access-groups` требуют общего App ID prefix (его даёт один Team).
- Xcode сам создаст App ID с wildcard-App-Group `group.ru.<ник>.fuckcensor` —
  проверь, что она включена во всех трёх таргетах (Xcode → App Groups).
- Если Xcode ругается на `keychain-access-groups` / `$(AppIdentifierPrefix)` —
  оставь как есть; Xcode подставит префикс сам.

## Шаг 4. Запуск на устройстве

1. Plug-in iOS-устройство, выбери его как destination.
2. Scheme **FuckCensor** → ⌘R (Run).
3. При первом запуске: Настройки → Профиль разработчика → доверяй разработчику.

## Шаг 5. Установи и доверь CA (однократно)

Без этого MITM TLS не заработает — Яндекс Музыка получит наш leaf-сертификат,
а устройство ему не доверяет.

1. В приложении: hero-кнопка **«Установить и включить»** (создаёт CA + leaf + ставит VPN-конфиг).
2. Раздел **«Корневой сертификат»** → **«Экспортировать CA (.cer)»** → сохрани файл.
3. Файлы → `FuckCensorCA.cer` → Поделиться → «Установить профиль» → установи.
4. **Настройки → Основные → VPN и управление устройством → доверие сертификатов →
   включи FuckCensor Root.** ← без шага 4 не работает.

## Шаг 6. Проверка

1. Включи hero-тумблер (статус: «Включён — подменяет Яндекс Музыку»).
2. Открой Яндекс Музыку, включи зацензуренный трек — играет без запикивания,
   удалённые треки появляются в альбомах.
3. В FuckCensor → «Последние замены» — список того, что подменилось.
4. Добавь виджет «FuckCensor» на рабочий стол (малый/средний) — переключай без открытия приложения.
5. Live Activity / Dynamic Island — индикатор активного перехвата (iOS 16.1+).

## Отладка

**Cert-pinning (главный риск варианта B).** Яндекс Музыка на iOS пинит сертификаты
`api.music.yandex.net`. Если пиннинг включён — наше MITM-подключение отбрасывается,
в приложении появится «Cert-pinning: Яндекс Музыка отвергла сертификат». Обход пиннинга
на non-jailbreak устройстве невозможен без пересборки IPA клиента. В этом случае
нужен **вариант A** (пересборка IPA ЯМ с подменой) или **вариант C** (отдельный плеер).
Проверь пиннинг первым делом.

**Network Extension не стартует.** Проверь: entitlements `com.apple.developer.networking.networkextension`
= `packet-tunnel-provider` во всех трёх таргетах; один Team; App Group включена; на устройстве
доверие разработчику. Лог: Window → Devices and Simulators → устройство → FuckCensor (и FuckCensorProxy).

**App Group недоступен** (в приложении «App Group: недоступен»): один Team + одна App Group
во всех трёх таргетах; пересобери после правки entitlements.

**RootCA: «собранный DER не парсится»** или TLS-handshake валится: компонент `RootCA.swift`
собирает X.509 DER вручную (RFC 5280) — возможны ошибки ASN.1, которые ловятся только
на устройстве. Сравни вывод `openssl x509 -inform DER -in ca.der -text` с ожидаемой
структурой (CA:TRUE, keyCertSign; leaf: serverAuth + SAN `DNS:api.music.yandex.net`).

**Логика подмены проверена отдельно:** точный Python-порт `SubstitutionEngine` прогнан
на реальной `list_v2.json` из GitHub — 3306 замен, `applyTrack`/`substituteFileInfo` PASS.
См. `download/FuckCensor_engine_verification.docx`.

## Что НЕ проверено (честно)

- Сборка и запуск на устройстве (нет Xcode в песочнице).
- Перехват потоков в `PacketTunnelProvider` / `ProxyServer` / `YandexMusicInterceptor` —
  реальный Swift, но не гонялся.
- RootCA DER-кодировщик — логика по RFC 5280, не тестировался на устройстве.
- Виджет / Live Activity — реальный Swift, не гонялся.
- **Cert-pinning — главный блокер**; если Яндекс Музыка его включает, вариант B не взлетит.

Статически устранено: `ContentView` без `import NetworkExtension`;
`VPNManager`/`DataStoreManager` без `import Combine`; `SubstitutionEngine.postProcessMeta`
(раньше вызывался, но не был определён — compile-blocker).
