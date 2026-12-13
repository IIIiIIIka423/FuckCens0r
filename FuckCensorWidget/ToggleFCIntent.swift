//  ToggleFCIntent.swift
//  FuckCensorWidget — AppIntent для интерактивной кнопки виджета (iOS 17+).
//
//  На iOS 17 виджет интерактивен: кнопка переключает туннель прямо на рабочем столе,
//  без открытия приложения. На iOS 16 виджет не интерактивен — там работает fallback
//  через deep-link fc://toggle (тап по виджету открывает приложение, оно переключает).

import AppIntents
import WidgetKit

@available(iOS 17.0, *)
struct ToggleFCIntent: AppIntent {
    static var title: LocalizedStringResource = "FuckCensor: вкл/выкл"
    static var description: IntentDescription? = "Переключает перехват Яндекс Музыки"

    func perform() async throws -> some IntentResult {
        await FCTunnelController.shared.toggle()
        // Обновить виджет, чтобы он сразу отразил новый статус.
        WidgetCenter.shared.reloadTimelines(forKind: "FuckCensorWidget")
        return .result()
    }
}
