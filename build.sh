#!/bin/bash
# build.sh — сборка FuckCensor для iOS (ВАРИАНТ B: Network Extension + MITM).
#
# Среда: macOS + Xcode 15+ и подключённое iOS-устройство (16.1+). Apple ID (free) ок для sideload.
# В этом Linux-песочнице нет Xcode — компилировать .ipa здесь нельзя. Этот скрипт запускаешь на Mac.
#
# Использование:
#   ./build.sh <твой-ник>          # подставит ник в bundle id / App Group / keychain
#
# Что делает:
#   1. Заменяет «yourname» → <твой-ник> во всех исходниках/entitlements/plist/project.yml.
#   2. Генерирует Xcode-проект из project.yml (xcodegen).
#   3. Открывает проект в Xcode — там выбираешь Team и запускаешь на устройстве.

set -e

NICK="${1:-$USER}"
echo "→ 1/3  Заменяем «yourname» → «$NICK»"
sed -i.bak "s/yourname/$NICK/g" \
    project.yml \
    FuckCensorCore/SharedConfig.swift \
    FuckCensor/VPNManager.swift \
    FuckCensor/Info.plist \
    FuckCensor/App.entitlements \
    FuckCensorProxy/Proxy.entitlements \
    FuckCensorWidget/FCTunnelController.swift \
    FuckCensorWidget/Widget.entitlements
find . -name '*.bak' -delete
echo "   bundle id станет ru.$NICK.fuckcensor (+ .proxy, + .widget); App Group group.ru.$NICK.fuckcensor"

echo "→ 2/3  Генерируем Xcode-проект (xcodegen)"
if ! command -v xcodegen >/dev/null 2>&1; then
    echo "   xcodegen не найден — ставим через brew"
    brew install xcodegen
fi
xcodegen generate
echo "   готово: FuckCensor.xcodeproj"

echo "→ 3/3  Открываем в Xcode"
open FuckCensor.xcodeproj

cat <<'NEXT'

─────────────────────────────────────────────────────────────────────────
ДАЛЬШЕ В XCODE (важно — прочитай BUILD.md для деталей):
  • Signing & Capabilities для ВСЕХ трёх таргетов: FuckCensor, FuckCensorProxy,
    FuckCensorWidget — один и тот же Team (нужен общий App ID prefix для App Group
    и keychain-access-groups).
  • Проверь, что App Group «group.ru.<ник>.fuckcensor» включена во всех трёх таргетах.
  • Plug-in iOS-устройство → scheme «FuckCensor» → Run.
  • В приложении: «Установить и включить» → «Экспортировать CA (.cer)» →
    установить профиль и в Настройках включить доверие FuckCensor Root.
─────────────────────────────────────────────────────────────────────────────────
NEXT
