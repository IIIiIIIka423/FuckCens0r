//  ContentView.swift
//  FuckCensor (контейнер-приложение) — главный экран.
//
//  По сути это per-app VPN: пользователь сам включает/выключает тумблером. Когда
//  включён — подменяются только HTTPS-ответы api.music.yandex.net для приложения
//  Яндекс Музыки; весь остальной трафик устройства проходит через расширение нетронутым
//  (plain-pipe). Выключил — Яндекс Музыка работает как обычно, FuckCensor ничего не трогает.

import SwiftUI
import NetworkExtension

struct ContentView: View {
    @EnvironmentObject var vpn: VPNManager
    @EnvironmentObject var data: DataStoreManager
    @EnvironmentObject var model: AppModel
    @State private var showCAGuide = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                heroToggle
                List {
                    substitutionSection
                    dataBaseSection
                    caSection
                    cacheSection
                    historySection
                }
                .listStyle(.insetGrouped)
            }
            .navigationTitle("FuckCensor")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { model.refresh(); data.checkAppGroup() } label: { Image(systemName: "arrow.clockwise") }
                }
            }
        }
    }

    // MARK: - Hero: главный тумблер on/off (центр экрана)

    private var heroToggle: some View {
        VStack(spacing: 10) {
            HStack(alignment: .center, spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("FuckCensor").font(.title2.bold())
                    Text(vpn.isInstalled ? "Перехват: только Яндекс Музыка" : "Не настроен")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { vpn.toggle() } label: {
                    Image(systemName: powerIcon(vpn.status))
                        .font(.system(size: 46, weight: .regular))
                        .foregroundStyle(powerColor(vpn.status))
                }
                .disabled(vpn.status == .connecting || vpn.status == .reasserting)
            }

            HStack(spacing: 6) {
                Circle().fill(powerColor(vpn.status)).frame(width: 8, height: 8)
                Text(statusText(vpn.status)).font(.subheadline).foregroundStyle(powerColor(vpn.status))
                Spacer()
            }

            if vpn.status == .connecting || vpn.status == .reasserting {
                ProgressView().controlSize(.small)
            }
            if !vpn.isInstalled {
                Button {
                    vpn.install { _ in vpn.reload(); vpn.start() }
                } label: {
                    Label("Установить и включить", systemImage: "checkmark.shield")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
            if let err = vpn.configError {
                Text(err).font(.caption).foregroundStyle(.red).lineLimit(2)
            }
        }
        .padding()
        .background(.regularMaterial)
    }

    // MARK: - Секции

    private var substitutionSection: some View {
        Section {
            Toggle("Подмена цензуры", isOn: Binding(
                get: { model.enabled }, set: { model.setEnabled($0) }
            ))
            if model.pinningBlocked {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Cert-pinning: Яндекс Музыка отвергла сертификат", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                    Text("MITM невозможен на этом устройстве — нужен вариант A (пересборка IPA) или C (отдельный плеер).")
                        .font(.caption2).foregroundStyle(.secondary)
                    if let err = model.lastMitmError {
                        Text(err).font(.caption2).foregroundStyle(.orange)
                    }
                }
            }
            HStack {
                Text("Замен всего")
                Spacer()
                Text("\(model.replacedCount)").foregroundStyle(.secondary)
            }
        } header: { Text("Подмена") }
        footer: { Text("Тумблер выше включает перехват. Здесь — включена ли сама подмена ответов (можно отдельно).") }
    }

    private var dataBaseSection: some View {
        Section {
            HStack {
                Image(systemName: model.reachable ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundStyle(model.reachable ? .green : .red)
                Text(model.reachable ? "GitHub доступен" : "GitHub недоступен (VPN?)")
            }
            if let sync = model.lastSync {
                Text("Обновлено: \(sync.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let err = model.lastError {
                Text(err).font(.caption).foregroundStyle(.orange)
            }
            Button("Обновить сейчас") {
                EngineProvider.shared.dataClient.syncNow()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { model.refresh() }
            }
        } header: { Text("База замен (FkCensorData)") }
    }

    private var caSection: some View {
        Section {
            HStack {
                Image(systemName: model.caReady ? "checkmark.seal.fill" : "exclamationmark.triangle")
                    .foregroundStyle(model.caReady ? .green : .orange)
                Text(model.caReady ? "CA и leaf-сертификаты готовы" : "CA не готов")
            }
            Button("Экспортировать CA (.cer) для установки") { data.exportCA() }
            Button(showCAGuide ? "Скрыть инструкцию" : "Как установить и доверять CA") {
                showCAGuide.toggle()
            }
            if showCAGuide { CAGuide() }
        } header: { Text("Корневой сертификат") }
        footer: { Text("Однократно: установи и доверь CA — без этого MITM не заработает.") }
    }

    private var cacheSection: some View {
        Section {
            HStack {
                Text("Размер кэша")
                Spacer()
                Text(DataStoreManager.format(data.audioCacheBytes)).foregroundStyle(.secondary)
            }
            HStack {
                Text("App Group")
                Spacer()
                Text(data.appGroupOK ? "OK" : "недоступен")
                    .foregroundStyle(data.appGroupOK ? .green : .red)
            }
            Button("Очистить кэш аудио", role: .destructive) {
                data.clearAudioCache(); model.refresh()
            }
        } header: { Text("Кэш аудио") }
    }

    private var historySection: some View {
        Section {
            if model.history.isEmpty {
                Text("Пока ничего не заменено").foregroundStyle(.secondary).font(.caption)
            } else {
                ForEach(model.history.prefix(20), id: \.trackId) { ev in
                    VStack(alignment: .leading) {
                        Text(ev.title.isEmpty ? "Трек \(ev.trackId)" : ev.title).font(.subheadline)
                        Text(ev.artist.isEmpty ? ev.url : ev.artist)
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Button("Очистить историю", role: .destructive) { model.clearHistory() }
            }
        } header: { Text("Последние замены") }
    }

    // MARK: - Helpers статуса

    private func powerIcon(_ s: NEVPNStatus) -> String {
        s == .connected ? "power.circle.fill" : "power.circle"
    }
    private func powerColor(_ s: NEVPNStatus) -> Color {
        switch s { case .connected: return .green; case .connecting, .reasserting: return .orange; default: return .secondary }
    }
    private func statusText(_ s: NEVPNStatus) -> String {
        switch s { case .connected: return "Включён — подменяет Яндекс Музыку"; case .connecting: return "Подключение…";
        case .reasserting: return "Переподключение…"; case .disconnected: return "Выключен — Яндекс Музыка как обычно";
        case .invalid: return "Не настроен"; default: return "—" }
    }
}

struct CAGuide: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("1. «Экспортировать CA (.cer)» → сохрани файл.")
            Text("2. Файлы → FuckCensorCA.cer → нажми → «Поделиться» → «Установить профиль».")
            Text("3. Настройки → Профиль загружен → установи.")
            Text("4. Настройки → Основные → об этом устройстве → доверие сертификатов → включи FuckCensor Root.")
            Text("⚠️ Без шага 4 MITM не заработает.")
        }
        .font(.caption).foregroundStyle(.secondary)
    }
}
