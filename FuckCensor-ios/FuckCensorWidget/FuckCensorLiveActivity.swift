//  FuckCensorLiveActivity.swift
//  Live Activity + Dynamic Island для активного перехвата FuckCensor.
//
//  Пока туннель включён — на экране блокировки и в Dynamic Island висит индикатор:
//  «FuckCensor активен» + счётчик замен. iOS 16.1+ (ActivityKit).

import ActivityKit
import WidgetKit
import SwiftUI

@available(iOS 16.1, *)
struct FuckCensorLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: FCActivityAttributes.self) { context in
            lockScreenPresentation(state: context.state)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label("FuckCensor", systemImage: context.state.connected ? "power.circle.fill" : "power.circle")
                        .foregroundStyle(context.state.connected ? .green : .secondary)
                        .font(.subheadline)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text("Замен: \(context.state.replacedCount)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Text(context.state.connected ? "Перехват активен — действует на Яндекс Музыку" : "Выключен")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            } compactLeading: {
                Image(systemName: "power.circle.fill")
                    .foregroundStyle(context.state.connected ? .green : .secondary)
            } compactTrailing: {
                Text("\(context.state.replacedCount)").font(.caption2).foregroundStyle(.secondary)
            } minimal: {
                Image(systemName: "power.circle.fill")
                    .foregroundStyle(context.state.connected ? .green : .secondary)
            }
        }
    }

    @ViewBuilder
    private func lockScreenPresentation(state: FCActivityAttributes.ContentState) -> some View {
        HStack(spacing: 10) {
            Image(systemName: state.connected ? "power.circle.fill" : "power.circle")
                .font(.title2).foregroundStyle(state.connected ? .green : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("FuckCensor").font(.headline)
                Text(state.connected ? "Перехват активен" : "Выключен")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 0) {
                Text("\(state.replacedCount)").font(.title3.bold())
                Text("замен").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(14)
    }
}
