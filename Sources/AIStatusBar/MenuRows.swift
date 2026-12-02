import SwiftUI
import AppKit

struct AccountRowView: View {
    let name: String
    let state: AccountState
    let kind: AccountKind
    var email: String? = nil
    var plan: String? = nil
    var accessibilityTitle: String? = nil
    /// Сколько чипов лимита модели помещается в уже показанную строку. Открытое
    /// меню ширину не меняет: лишние чипы ждут пересборки после закрытия, иначе
    /// содержимое вылезло бы за края строки.
    var maxScopedChips: Int = .max
    /// Время сброса у исчерпанных чипов. При обновлении открытого меню, когда
    /// строке не хватает ширины, его убираем, а чип оставляем: «FABLE · 100%»
    /// полезнее пропавшего чипа. Время вернётся при следующем открытии.
    var showsResets: Bool = true

    @State private var hovered = false

    // Одна строка: identity = email вместо generic-имени (та же fallback-логика,
    // что в тултипе менюбара), суффикс сервиса — один email может быть и на
    // Claude, и на Codex. Кольца убраны (на 16pt дуга не читается). Правая часть —
    // «D2, только цифры», см. комментарий у windows(usage:). Полные слова
    // («resets», тариф) — только в тултипах.
    private var serviceSuffix: String {
        switch kind {
        case .claudeMain, .claudeOAuth: return "Claude"
        case .codex, .codexOAuth: return "Codex"
        case .grok: return "Grok"
        case .google: return "Google"
        }
    }

    private var serviceLabel: String {
        switch kind {
        case .claudeMain, .claudeOAuth: return "Claude Code"
        case .codex, .codexOAuth: return "Codex"
        case .grok: return "Grok"
        case .google: return "Google Antigravity"
        }
    }

    /// Дефолтное имя ничего не говорит — показываем email, когда он есть.
    /// Общая точка для строки меню и шапки сабменю деталей.
    static func resolvedName(name: String, email: String?) -> String {
        Account.isGenericPlaceholderName(name) ? (email ?? name) : name
    }

    private var resolvedName: String { Self.resolvedName(name: name, email: email) }

    // «Claude · Claude» у дефолтного имени без email — дубль: суффикс различает
    // сервисы при одинаковых identity, а тут identity и есть имя сервиса. Проверка
    // по префиксу (не точному равенству), чтобы «Claude 2» тоже не тащило за собой
    // лишний « · Claude» — префикс уже называет сервис.
    private var showsSuffix: Bool { !resolvedName.hasPrefix(serviceSuffix) }

    /// Детализация одного окна для сабменю аккаунта (выбор владельца 12.07:
    /// детали выпадают вправо сабменю; одна строка на окно, без пересчётов
    /// вроде «49% left» — фидбэк «избавимся от лишнего»).
    static func windowDetail(title: String, window: UsageWindow?)
        -> (summary: String, reset: String?, forecast: String?) {
        guard let window else { return ("\(title) — no data", nil, nil) }
        let summary = "\(title) — \(displayPercent(window.utilization))%"
        var reset: String? = nil
        if let resetsAt = window.resetsAt, let absolute = ResetClock.label(resetsAt) {
            let rel = RelativeDateTimeFormatter(); rel.unitsStyle = .full
            reset = "resets \(absolute) (\(rel.localizedString(for: resetsAt, relativeTo: .now)))"
        }
        var forecast: String? = nil
        if let projected = window.projectedExhaustion, let label = ResetClock.label(projected) {
            forecast = "At this pace, hits 100% ~\(label)"
        }
        return (summary, reset, forecast)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            (Text(resolvedName)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundColor(hovered ? Color.white : Color.primary)
             + Text(showsSuffix ? " · \(serviceSuffix)" : "")
                .font(.system(size: 11))
                .foregroundColor(hovered ? Color.white.opacity(0.85) : Color(nsColor: .secondaryLabelColor)))
                .lineLimit(1)
                .truncationMode(.middle)
            if case .stale = state {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 10)).foregroundStyle(.orange)
            }
            // Identity гибкая, сегменты окон прижаты вправо: фиксированная ширина
            // выравнивает проценты и времена в столбцы между строками.
            Spacer(minLength: 12)
            switch state {
            case .pending:
                windows(usage: nil)
            case .failed(let badge):
                Label(MenuPresentation.statusLines(for: .failed(badge: badge)).first ?? badge,
                      systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11)).foregroundStyle(.orange)
                    // Длинный бейдж («Antigravity session unavailable») не должен
                    // переносить строку фиксированной высоты 25pt.
                    .lineLimit(1)
                    .truncationMode(.tail)
                    // Причина ошибки важнее длинного email слева — режется имя.
                    .layoutPriority(1)
            case .ok(let usage, _), .stale(let usage, _, _):
                if let message = usage.statusMessage {
                    Text(message).font(.system(size: 10.5)).foregroundStyle(
                        hovered ? Color.white.opacity(0.85) : Color(nsColor: .secondaryLabelColor))
                        .lineLimit(1)
                } else {
                    windows(usage: usage)
                }
            }
            // Системную стрелку сабменю view-item не рисует — повторяем её своей:
            // labelColor и 11pt semibold совпадают по контрасту и весу с Settings.
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(hovered ? Color.white : Color(nsColor: .labelColor))
                .padding(.leading, 2)
        }
        .padding(.horizontal, 12)
        // rowWidth (316pt) задаёт компактную исходную ширину меню. После того как AppKit
        // добавляет системные поля и колонку сабменю, строка растягивается на всю
        // получившуюся ширину — подсветка и стрелка доходят до правого края.
        .frame(minWidth: MenuRowFactory.rowWidth(for: state, maxScopedChips: maxScopedChips,
                                                 showsResets: showsResets), maxWidth: .infinity,
               minHeight: MenuRowFactory.rowHeight, maxHeight: MenuRowFactory.rowHeight,
               alignment: .leading)
        // Нативная подсветка выделения: кастомные view-строки NSMenu сам не
        // подсвечивает — рисуем акцентный rounded-rect с инсетом 5pt, как у
        // системных пунктов; цвет — системный selection (следует за акцентом юзера).
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(Color(nsColor: .selectedContentBackgroundColor))
                .opacity(hovered ? 1 : 0)
                .padding(.horizontal, 5)
        )
        .onHover { hovered = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilityTitle ?? resolvedName))
    }

    // Дизайн «F2 — раздельные плашки» (выбор владельца 12.07, эволюция «D2 — только
    // цифры»): каждое окно в своей плашке-чипе (слева всегда 5h, справа 7d), по
    // паттерну капсул Control Center, но со скруглённым прямоугольником — «не
    // колбаской». Внутри чипа только процент: серый пока спокойно (<70), оранжевый
    // ≥70, красный ≥90. Исключения ровно два: исчерпанное окно дописывает время
    // возврата (главный вопрос в этот момент), оранжевая молния = burn-rate прогноз
    // своего окна (цифры выглядят спокойно, а окно кончится до сброса). Красной
    // молнии нет — исчерпание видно по 100%. Метки окон, слова и детали — в тултипе.
    @ViewBuilder
    private func windows(usage: Usage?) -> some View {
        HStack(spacing: 6) {
            // Лимит модели — только у аккаунта, которому провайдер его отдал:
            // «FABLE · 57%», метка — имя модели капсом, как «5H»/«7D». Стоит ПЕРЕД
            // окнами: 5H и 7D прижаты к правому краю во всех строках и остаются
            // одним столбцом (третьим чипом он сдвигал их влево у своей строки).
            ForEach(Array((usage?.scoped ?? []).prefix(maxScopedChips)), id: \.label) { limit in
                WindowChip(title: MenuPresentation.scopedTitle(limit), short: limit.label.uppercased(),
                           window: limit.window, hovered: hovered, showsReset: showsResets,
                           showsForecast: showsResets)
            }
            WindowChip(title: "5-hour window", short: "5H", window: usage?.fiveHour, hovered: hovered,
                       showsReset: showsResets)
            WindowChip(title: "Weekly window", short: "7D", window: usage?.sevenDay, hovered: hovered,
                       showsReset: showsResets)
        }
        // Кластер окон не сжимается — при длинной identity усекается она, не цифры.
        .layoutPriority(1)
    }

}

/// Абсолютное время сброса окна: сегодня — «19:00», иначе — «Tu 09:00»
/// (двухбуквенный день, локале-зависимые форматы). Владелец 11.07: конкретное
/// время полезнее, чем «через сколько часов», — показываем его всегда.
enum ResetClock {
    static func label(_ date: Date?, now: Date = .now, calendar: Calendar = .current) -> String? {
        guard let date else { return nil }
        if date <= now { return "now" }
        let f = DateFormatter()
        f.timeZone = calendar.timeZone
        if calendar.isDate(date, inSameDayAs: now) {
            f.setLocalizedDateFormatFromTemplate("jm")
        } else {
            f.setLocalizedDateFormatFromTemplate("EEEEEE jm")
        }
        return f.string(from: date)
    }
}

/// Плашка-чип одного окна: процент, окрашенный порогом — серый пока спокойно
/// (<70), оранжевый ≥70, красный ≥90 (semibold + tabular). Исчерпанное окно
/// (>99%) — единственное, кому цифры мало: дописывает время возврата
/// «100% · 13:44». Молния слева — burn-rate прогноз этого окна.
/// `window == nil` — «—». Форма — скруглённый прямоугольник (не капсула),
/// заливка quaternary — как системные чипы.
private struct WindowChip: View {
    let title: String
    /// Метка окна внутри чипа (фидбэк 16.11: «помечать, что это за лимит»;
    /// затем «капсом, через точку по центру»): «5H · 42%», «7D · 87%». Метка и
    /// точка тоньше и мельче цифры, чтобы главным оставался процент.
    let short: String
    let window: UsageWindow?
    var hovered: Bool = false
    var showsReset: Bool = true
    /// Молнию прогноза у чипа модели при обновлении открытого меню тоже убираем,
    /// если иначе чип не влезает: она появляется посреди сессии и шире на 13pt.
    var showsForecast: Bool = true

    // Семантически правильный фон чипа — fill-роль, не label-роль: label-цвета
    // по HIG предназначены для текста. systemFill появился в macOS 14;
    // на 13 остаёмся на quaternaryLabel (визуально эквивалентен).
    static var chipFill: Color {
        if #available(macOS 14.0, *) {
            return Color(nsColor: .quaternarySystemFill)
        }
        return Color(nsColor: .quaternaryLabelColor)
    }

    // Правила «что дописать к проценту» — статикой: по ним же MenuRowFactory
    // меряет ширину чипа, и расхождение дало бы обрезанный чип.
    static func isExhausted(_ window: UsageWindow?) -> Bool { (window?.utilization ?? 0) > 99 }

    static func showsForecast(_ window: UsageWindow?) -> Bool {
        guard let window else { return false }
        return window.utilization <= 99 && window.projectedExhaustion != nil
    }

    static func resetSuffix(_ window: UsageWindow?) -> String {
        guard isExhausted(window), let time = ResetClock.label(window?.resetsAt) else { return "" }
        return " · \(time)"
    }

    private var forecast: Bool { showsForecast && Self.showsForecast(window) }

    /// ≥70 / ≥90 — залитая плашка с белым текстом (фидбэк 16.11: цветная цифра
    /// на сером чипе читалась плохо, заливка видна издалека).
    private var alertFill: Color? {
        guard let util = window?.utilization else { return nil }
        if util >= 90 { return Color(nsColor: .asbDangerFill) }
        if util >= 70 { return Color(nsColor: .asbWarnFill) }
        return nil
    }

    /// Текст на залитой плашке: на мягком оранжевом — тёмно-коричневый
    /// (белый там 2.1:1), на красном — белый.
    private var plateText: Color? {
        guard let util = window?.utilization, util >= 70 else { return nil }
        return util >= 90 ? .white : Color(nsColor: .asbWarnFillText)
    }

    private var percentColor: Color {
        if let plateText { return plateText }
        if hovered { return .white }
        guard window != nil else { return Color(nsColor: .tertiaryLabelColor) }
        return Color(nsColor: .secondaryLabelColor)
    }

    private var resetSuffix: String { showsReset ? Self.resetSuffix(window) : "" }

    var body: some View {
        HStack(spacing: 4) {
            if forecast {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(plateText ?? (hovered ? Color.white : Color(nsColor: .asbWarn)))
            }
            (Text(short + " · ")
                .font(.system(size: 10))
                .foregroundColor(plateText ?? (hovered ? .white : Color(nsColor: .secondaryLabelColor)))
             + Text(window.map { "\(displayPercent($0.utilization))%" } ?? "—")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(percentColor)
             + Text(resetSuffix)
                .font(.system(size: 11))
                // На выделенной (синей) строке серые тексты теряют контраст — в белый.
                // На залитой плашке — чистый белый: white@0.85 на #D92D20 даёт ~3.9:1.
                .foregroundColor(plateText
                                 ?? (hovered ? .white.opacity(0.85) : Color(nsColor: .secondaryLabelColor))))
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, 7)
        // В живом NSMenu текстовый бокс резолвится с лишним лидингом снизу —
        // при симметричном паддинге цифры прижимаются к верху чипа (замер:
        // ~9px сверху против ~14px снизу @2x). Асимметрия центрирует глифы;
        // офскрин-рендер (RowRenderTests) этого квирка не воспроизводит.
        .padding(.top, 3)
        .padding(.bottom, 2)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                // Залитая плашка остаётся залитой и на выделенной строке —
                // уровень тревоги не должен пропадать под курсором.
                .fill(alertFill ?? (hovered ? Color.white.opacity(0.18) : Self.chipFill))
        )
        .help(MenuPresentation.windowTooltip(title: title, window: window))
    }
}

enum MenuRowFactory {
    // 316 (было 260): метки «5H · »/«7D · » в чипах (16.11) добавили ~56pt —
    // без запаса identity аккаунта («sasha@example.com») усекалась.
    static let rowWidth: CGFloat = 316
    /// Ширина чипа по его настоящему тексту, а не константой: «FABLE · 57%» ~80pt,
    /// исчерпанный «FABLE · 100% · Tu 09:00» заметно шире. Шрифты и отступы — те
    /// же, что в WindowChip.body; 6 — промежуток в ряду чипов, 2 — запас на
    /// расхождение метрик AppKit и SwiftUI.
    static func chipWidth(short: String, window: UsageWindow?, showsReset: Bool = true,
                          showsForecast: Bool = true) -> CGFloat {
        let text = NSMutableAttributedString(string: short + " · ",
                                             attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)])
        // Место под «100%» держим всегда: иначе чип, доросший с 99 до 100 при
        // открытом меню, на цифру шире своей строки и пропадает.
        text.append(NSAttributedString(
            string: window == nil ? "—" : "100%",
            attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)]))
        if showsReset {
            text.append(NSAttributedString(string: WindowChip.resetSuffix(window),
                                           attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)]))
        }
        var width = text.size().width.rounded(.up) + 14 + 6 + 2
        if showsForecast && WindowChip.showsForecast(window) { width += 9 + 4 }   // молния + её отступ
        return width
    }

    /// Ширина, которую чип лимита модели добавляет строке. Шире становится только
    /// строка такого аккаунта; остальные NSMenu растянет под неё сам.
    static func scopedChipWidth(_ limit: ScopedLimit, showsReset: Bool = true) -> CGFloat {
        chipWidth(short: limit.label.uppercased(), window: limit.window, showsReset: showsReset,
                  showsForecast: showsReset)
    }

    /// Сколько добавляет время сброса у исчерпанного окна 5H или 7D. Базовые 316pt
    /// рассчитаны на чипы без него; без этой добавки два исчерпанных окна и чип
    /// модели съедали имя аккаунта до одной буквы.
    private static func resetExtra(short: String, window: UsageWindow?) -> CGFloat {
        guard !WindowChip.resetSuffix(window).isEmpty else { return 0 }
        return chipWidth(short: short, window: window) - chipWidth(short: short, window: window, showsReset: false)
    }

    static func rowWidth(for state: AccountState, maxScopedChips: Int = .max,
                         showsResets: Bool = true) -> CGFloat {
        switch state {
        case .ok(let usage, _), .stale(let usage, _, _):
            guard usage.statusMessage == nil else { return rowWidth }
            let scoped = usage.scoped.prefix(max(0, maxScopedChips))
                .map { scopedChipWidth($0, showsReset: showsResets) }.reduce(0, +)
            let resets = showsResets
                ? resetExtra(short: "5H", window: usage.fiveHour) + resetExtra(short: "7D", window: usage.sevenDay)
                : 0
            return rowWidth + scoped + resets
        case .pending, .failed:
            return rowWidth
        }
    }

    /// Как показать свежие данные в уже открытой строке шириной `width`. Открытое
    /// меню ширину не меняет, поэтому: всё влезает — показываем всё; нет — сперва
    /// убираем время сброса, и только потом чипы модели, которым не хватило места
    /// (строка, построенная на .pending без чипа). Лишнее вернётся после закрытия меню.
    static func inPlaceLayout(width: CGFloat, state: AccountState) -> (maxScopedChips: Int, showsResets: Bool) {
        if rowWidth(for: state) <= width + 0.5 { return (.max, true) }
        let usage: Usage
        switch state {
        case .ok(let current, _), .stale(let current, _, _): usage = current
        case .pending, .failed: return (0, true)
        }
        // Сначала больше чипов, при равном числе — со временем сброса: время
        // убираем, только если без этого теряется чип или строка не влезает.
        func fits(_ count: Int, _ resets: Bool) -> Bool {
            rowWidth(for: state, maxScopedChips: count, showsResets: resets) <= width + 0.5
        }
        for count in stride(from: usage.scoped.count, through: 0, by: -1) {
            if fits(count, true) { return (count, true) }
            if fits(count, false) { return (count, false) }
        }
        return (0, false)
    }
    // Одна текстовая строка 12.5pt + по ~5pt воздуха сверху/снизу (V2-B,
    // выбор владельца 12.07 — ниже и плотнее двухстрочного варианта).
    static let rowHeight: CGFloat = 25
    static func item(for account: Account, state: AccountState) -> NSMenuItem {
        let item = NSMenuItem()
        let accessibilityTitle = MenuPresentation.accessibilityTitle(account: account, state: state)
        let row = AccountRowView(name: account.name, state: state, kind: account.kind,
                                 email: account.email, plan: account.plan,
                                 accessibilityTitle: accessibilityTitle)
        let host = NSHostingView(rootView: row)
        // Disable NSHostingView's own intrinsic-size layout so it can't leave stale sizing
        // slack in the parent NSMenu window (the "gap after Quit" gotcha). macOS 13+.
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: rowWidth(for: state), height: rowHeight)
        host.autoresizingMask = [.width]
        item.view = host
        // Title у view-item не рисуется (NSMenuItem.view забирает отрисовку),
        // но продолжает питать type-select и VoiceOver — заполняем всегда.
        item.title = accessibilityTitle
        item.representedObject = account.id
        return item
    }
}
