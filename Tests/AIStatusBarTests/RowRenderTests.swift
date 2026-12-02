import XCTest
import SwiftUI
@testable import AIStatusBar

/// Не проверка, а инструмент: рендерит AccountRowView во всех состояниях в PNG,
/// чтобы смотреть вёрстку строки без запуска приложения и открытия меню.
/// Запуск: `AISTATUSBAR_RENDER_DIR=/tmp/rows swift test --filter RowRenderTests`
/// Без переменной окружения — скип (в обычном прогоне ничего не пишет).
/// `AISTATUSBAR_RENDER_APPEARANCE=light` — светлая тема (по умолчанию тёмная).
/// Кроме отдельных строк пишет `menu.png` — все строки стопкой на общей ширине,
/// как в открытом меню: так видно, ровно ли стоят колонки 5H/7D.
final class RowRenderTests: XCTestCase {
    @MainActor
    func testRenderRowStates() throws {
        guard let dir = ProcessInfo.processInfo.environment["AISTATUSBAR_RENDER_DIR"] else {
            throw XCTSkip("set AISTATUSBAR_RENDER_DIR to render row previews")
        }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let light = ProcessInfo.processInfo.environment["AISTATUSBAR_RENDER_APPEARANCE"] == "light"
        let appearance = NSAppearance(named: light ? .aqua : .darkAqua)
        NSApplication.shared.appearance = appearance
        let now = Date()
        let exhausted = Usage(
            fiveHour: UsageWindow(utilization: 100, resetsAt: now.addingTimeInterval(82 * 60)),
            sevenDay: UsageWindow(utilization: 87, resetsAt: now.addingTimeInterval(2.6 * 86400)))
        let working = Usage(
            fiveHour: UsageWindow(utilization: 42, resetsAt: now.addingTimeInterval(3.2 * 3600),
                                   projectedExhaustion: now.addingTimeInterval(2 * 3600)),
            sevenDay: UsageWindow(utilization: 18, resetsAt: now.addingTimeInterval(4.8 * 86400)))
        let calm = Usage(
            fiveHour: UsageWindow(utilization: 8, resetsAt: now.addingTimeInterval(4.6 * 3600)),
            sevenDay: UsageWindow(utilization: 74, resetsAt: now.addingTimeInterval(1.9 * 86400)))

        func scoped(_ percent: Double) -> Usage {
            Usage(fiveHour: UsageWindow(utilization: 12, resetsAt: now.addingTimeInterval(3 * 3600)),
                  sevenDay: UsageWindow(utilization: 87, resetsAt: now.addingTimeInterval(4.7 * 86400)),
                  scoped: [ScopedLimit(label: "Fable",
                                       window: UsageWindow(utilization: percent,
                                                           resetsAt: now.addingTimeInterval(4.7 * 86400)))])
        }

        let rows: [(String, AccountRowView)] = [
            ("1-exhausted", AccountRowView(name: "Personal", state: .ok(exhausted, fetchedAt: now),
                                           kind: .claudeOAuth, email: "sasha@example.com", plan: "Max 20x")),
            ("2-working", AccountRowView(name: "Work", state: .ok(working, fetchedAt: now),
                                         kind: .claudeMain, email: "work@example.com", plan: "Pro")),
            ("3-calm-yellow7d", AccountRowView(name: "Codex", state: .ok(calm, fetchedAt: now),
                                               kind: .codex, email: "sasha@example.com", plan: "Plus")),
            ("4-stale", AccountRowView(name: "Personal", state: .stale(working, fetchedAt: now, badge: "offline"),
                                       kind: .claudeOAuth, plan: "Max 20x")),
            ("5-pending", AccountRowView(name: "Claude", state: .pending, kind: .claudeMain)),
            ("6-failed", AccountRowView(name: "Codex", state: .failed(badge: MenuPresentation.authFailureBadge), kind: .codex)),
            // Дефолтное имя + известный email → в identity показывается email (V2-B).
            ("7-default-name-email", AccountRowView(name: "Claude", state: .ok(calm, fetchedAt: now),
                                                    kind: .claudeOAuth, email: "long.display.name@example.com", plan: "Max 20x")),
            // Лимит модели третьим чипом: спокойный и исчерпанный (дописывает время сброса).
            ("8-scoped", AccountRowView(name: "Personal", state: .ok(scoped(57), fetchedAt: now),
                                        kind: .claudeOAuth, email: "user@example.com", plan: "Max 20x")),
            ("9-scoped-exhausted", AccountRowView(name: "Claude", state: .ok(scoped(100), fetchedAt: now),
                                                  kind: .claudeOAuth, email: "long.account.name@example.com", plan: "Max 20x")),
            // Длинный текст ошибки Google обязан уместиться в одну строку.
            ("10-google-failed", AccountRowView(name: "Google", state: .failed(badge: MenuPresentation.googleAuthFailureBadge),
                                                kind: .google)),
        ]
        // Рендер через NSHostingView + cacheDisplay, как в реальном меню:
        // ImageRenderer теряет текст с динамическими NSColor-label-цветами
        // (secondary/tertiary) — сегменты просто не рисуются.
        func write<V: View>(_ view: V, width: CGFloat, height: CGFloat, to name: String) throws {
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: width, height: height)
            host.appearance = appearance
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                XCTFail("render failed for \(name)"); return
            }
            host.cacheDisplay(in: host.bounds, to: rep)
            guard let png = rep.representation(using: .png, properties: [:]) else {
                XCTFail("png failed for \(name)"); return
            }
            try png.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
        }
        for (name, row) in rows {
            try write(row, width: MenuRowFactory.rowWidth(for: row.state),
                      height: MenuRowFactory.rowHeight, to: name)
        }
        // Меню целиком: NSMenu растягивает все строки до самой широкой.
        let menuWidth = rows.map { MenuRowFactory.rowWidth(for: $0.1.state) }.max() ?? MenuRowFactory.rowWidth
        let menu = VStack(spacing: 0) {
            ForEach(rows.indices, id: \.self) { index in
                rows[index].1.frame(width: menuWidth, height: MenuRowFactory.rowHeight)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        try write(menu, width: menuWidth, height: MenuRowFactory.rowHeight * CGFloat(rows.count), to: "menu")
    }
}
