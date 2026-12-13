//  FCActivityAttributes.swift
//  Общая модель Live Activity для FuckCensor (shared: контейнер + виджет).
//
//  Live Activity показывает активный перехват на экране блокировки и в Dynamic Island,
//  пока туннель включён. Старт/стоп — из VPNManager контейнера; презентация — из виджета.
//  iOS 16.1+ (ActivityKit).

import ActivityKit

@available(iOS 16.1, *)
public struct FCActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        public var connected: Bool
        public var replacedCount: Int
        public init(connected: Bool, replacedCount: Int) {
            self.connected = connected
            self.replacedCount = replacedCount
        }
    }
    public var name: String = "FuckCensor"
    public init() {}
}
