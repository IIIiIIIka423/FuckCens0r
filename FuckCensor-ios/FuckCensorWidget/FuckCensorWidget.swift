//  FuckCensorWidget.swift
//  FuckCensorWidget — виджет на главный экран с тумблером FuckCensor.
//
//  Показывает статус перехвата (вкл/выкл), счётчик замен и (в среднем размере) мини-историю
//  последних замен из App Group. Тап переключает:
//    • iOS 17+ — интерактивная кнопка (AppIntent), переключает без открытия приложения;
//    • iOS 16  — deep-link fc://toggle: тап открывает приложение, оно переключает.
//
//  Бандл также содержит Live Activity (Dynamic Island) — FuckCensorLiveActivity (iOS 16.1+).

import WidgetKit
import SwiftUI
import NetworkExtension

// MARK: - Timeline

struct FCStatusEntry: TimelineEntry {
    let date: Date
    let status: NEVPNStatus
    let installed: Bool
    let replacedCount: Int
    let history: [FCHistoryItem]
}

struct FCTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> FCStatusEntry {
        FCStatusEntry(date: .now, status: .connected, installed: true, replacedCount: 0, history: [])
    }

    func getSnapshot(in context: Context, completion: @escaping (FCStatusEntry) -> Void) {
        snapshot { completion($0) }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<FCStatusEntry>) -> Void) {
        snapshot { entry in
            // Статус туннеля меняется по событиям, а не по таймеру; обновляем виджет
            // каждые 5 минут (минимум) + принудительно после toggle (reloadTimelines в AppIntent).
            completion(Timeline(entries: [entry], policy: .after(.now.addingTimeInterval(300))))
        }
    }

    private func snapshot(_ done: @escaping (FCStatusEntry) -> Void) {
        Task {
            async let s = FCTunnelController.shared.currentStatus()
            async let inst = FCTunnelController.shared.isInstalled()
            let cnt = FCTunnelController.shared.replacedCount
            let hist = FCTunnelController.shared.historyPreview(3)
            let entry = FCStatusEntry(date: .now, status: await s, installed: await inst, replacedCount: cnt, history: hist)
            done(entry)
        }
    }
}

// MARK: - Widget

struct FuckCensorWidget: Widget {
    let kind = "FuckCensorWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: FCTimelineProvider()) { entry in
            FuckCensorWidgetView(entry: entry)
                .modifier(WidgetBackground())
        }
        .configurationDisplayName("FuckCensor")
        .description("Включение/выключение перехвата Яндекс Музыки + история замен")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

// MARK: - Bundle

@main
struct FuckCensorWidgetBundle: WidgetBundle {
    var body: some Widget {
        FuckCensorWidget()
        if #available(iOS 16.1, *) { FuckCensorLiveActivity() }
    }
}

// MARK: - View

struct FuckCensorWidgetView: View {
    let entry: FCStatusEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        content
            .modifier(InteractiveToggle())
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 8) {
            // ── шапка: статус ──
            HStack(spacing: 8) {
                Image(systemName: entry.status == .connected ? "power.circle.fill" : "power.circle")
                    .font(.system(size: 30))
                    .foregroundStyle(powerColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("FuckCensor").font(.headline)
                    Text(statusText).font(.caption2).foregroundStyle(.secondary)
                }
                Spacer()
            }

            // ── средний размер: мини-история последних замен ──
            if family == .systemMedium && !entry.history.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Text("Последние замены").font(.caption2.bold()).foregroundStyle(.secondary)
                    ForEach(entry.history.prefix(3), id: \.trackId) { h in
                        HStack(spacing: 6) {
                            Image(systemName: "music.note").font(.caption2).foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(h.title.isEmpty ? "Трек \(h.trackId)" : h.title)
                                    .font(.caption).lineLimit(1)
                                if !h.artist.isEmpty {
                                    Text(h.artist).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            Spacer()
                        }
                    }
                }
            }

            Spacer(minLength: 0)

            // ── футер: счётчик / статус настройки ──
            HStack {
                Text("Замен: \(entry.replacedCount)").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                if !entry.installed {
                    Text("не настроен").font(.caption2).foregroundStyle(.orange)
                }
            }
        }
        .padding(12)
    }

    private var powerColor: Color {
        switch entry.status {
        case .connected: return .green
        case .connecting, .reasserting: return .orange
        default: return .secondary
        }
    }

    private var statusText: String {
        switch entry.status {
        case .connected: return "Включён — подменяет ЯМ"
        case .connecting: return "Подключение…"
        case .reasserting: return "Переподключение…"
        case .disconnected: return "Выключен"
        case .invalid: return "Не настроен"
        default: return "—"
        }
    }
}

/// Обёртка: на iOS 17 — интерактивная кнопка (AppIntent); на iOS 16 — deep-link.
private struct InteractiveToggle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            Button(intent: ToggleFCIntent()) { content }.buttonStyle(.plain)
        } else {
            Link(destination: URL(string: "fc://toggle")!) { content }
        }
    }
}

/// Фон виджета: containerBackground доступен только в iOS 17+; на iOS 16 фон ставит система.
private struct WidgetBackground: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.containerBackground(.fill.tertiary, for: .widget)
        } else {
            content
        }
    }
}
