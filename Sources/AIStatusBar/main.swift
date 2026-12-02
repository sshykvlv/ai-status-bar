import AppKit
import ServiceManagement
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var store: AccountStore!
    private var poller: Poller!
    private var system: SystemMenuController!
    private let menu = NSMenu()
    private var appearanceObservation: NSKeyValueObservation?
    private var wakeObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ note: Notification) {
        // Ставим иконку ПЕРВЫМ делом, чтобы она появилась сразу. AccountStore()
        // синхронно читает Keychain-запись Claude Code — при первом запуске это
        // вызывает диалог доступа, который заблокировал бы поток; к этому моменту
        // иконка уже на экране, так что приложение не выглядит зависшим.
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = IconRenderer.image(levels: [])
        menu.delegate = self
        statusItem.menu = menu

        store = AccountStore()
        poller = Poller(store: store)
        system = SystemMenuController()
        poller.onUpdate = { [weak self] _ in self?.render() }
        poller.onAlerts = { events in
            guard UserDefaults.standard.bool(forKey: Self.usageAlertsKey) else { return }
            Notifier.deliver(events)
        }
        rebuildMenu()
        renderIcon()
        poller.start()
        if SystemMenuController.isEnabled { system.start() }
        Updates.check(announce: false)
        if MockData.enabled,
           ProcessInfo.processInfo.environment["AISTATUSBAR_OPEN_MENU"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                // Dev-помощник для скриншотов (см. MockData): иконку может спрятать
                // переполненная строка меню — AISTATUSBAR_POPUP=1 показывает меню
                // посреди экрана, AISTATUSBAR_APPEARANCE=light|dark — тему.
                if ProcessInfo.processInfo.environment["AISTATUSBAR_POPUP"] != nil,
                   let screen = NSScreen.main {
                    NSApp.activate(ignoringOtherApps: true)
                    switch ProcessInfo.processInfo.environment["AISTATUSBAR_APPEARANCE"] {
                    case "light": NSApp.appearance = NSAppearance(named: .aqua)
                    case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
                    default: break
                    }
                    let at = NSPoint(x: screen.frame.midX - 150, y: screen.frame.midY + 200)
                    self.menu.popUp(positioning: nil, at: at, in: nil)
                } else {
                    self.statusItem.button?.performClick(nil)
                }
            }
        }

        // Colored (non-template) icons don't auto-retint on light/dark switch like
        // template images do — re-render whenever the effective appearance changes.
        appearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor in self?.renderIcon() }
        }

        // Конкуренты после закрытой крышки показывают старые цифры, пока юзер сам не
        // откроет меню — опрашиваем сразу по пробуждению. pollNow() уже дедупит вызовы
        // младше 10с, так что это безопасно даже если сон был совсем коротким.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.poller.pollAfterWake() }
        }
    }

    // «Щель под Quit» v2 (12.07): полная пересборка меню, пока оно ОТКРЫТО
    // (poll приходит через menuWillOpen → render), оставляет NSMenu-окну старую
    // высоту — снизу появляется пустое место. Пока меню открыто, строки
    // обновляем на месте (rootView того же NSHostingView), а пересборку
    // откладываем до закрытия.
    private var menuIsOpen = false

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === self.menu else { return }
        menuIsOpen = true
        // Содержимое сабменю освежается ЗДЕСЬ, до первого показа их окон.
        // Мутация в menuNeedsUpdate (в момент раскрытия) оставляла окну сабменю
        // старую высоту — «щель после Remove», тот же AppKit-квирк, что и щель
        // под Quit при пересборке открытого меню (фикс v2).
        for item in self.menu.items {
            guard let id = item.representedObject as? UUID,
                  let account = store.accounts.first(where: { $0.id == id }),
                  let sub = item.submenu else { continue }
            populateAccountSubmenu(sub, account: account)
        }
        if SystemMenuController.isEnabled { system.menuWillOpen() }
        poller.pollNow()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
        if SystemMenuController.isEnabled { system.menuDidClose() }
        rebuildMenu()   // подхватить возможные изменения состава аккаунтов
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        for account in store.accounts {
            let item = MenuRowFactory.item(for: account, state: poller.state(for: account.id))
            item.submenu = accountSubmenu(account)
            menu.addItem(item)
        }
        if SystemMenuController.isEnabled {
            menu.addItem(.separator())
            system.items().forEach(menu.addItem)
        }
        menu.addItem(.separator())
        addAction(MenuPresentation.topLevelActionTitles[0], #selector(addAccount))
        menu.addItem(.separator())
        let settings = NSMenuItem(title: MenuPresentation.topLevelActionTitles[1], action: nil,
                                  keyEquivalent: "")
        settings.submenu = settingsSubmenu()
        menu.addItem(settings)
        addAction(MenuPresentation.topLevelActionTitles[2], #selector(showAbout))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: MenuPresentation.topLevelActionTitles[3],
                                action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    @discardableResult
    private func addAction(_ title: String, _ sel: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return item
    }

    private func settingsSubmenu() -> NSMenu {
        let submenu = NSMenu()
        let login = NSMenuItem(title: MenuPresentation.settingsActionTitles[0],
                               action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        submenu.addItem(login)

        let alerts = NSMenuItem(title: MenuPresentation.settingsActionTitles[1],
                                action: #selector(toggleUsageAlerts), keyEquivalent: "")
        alerts.target = self
        alerts.state = UserDefaults.standard.bool(forKey: Self.usageAlertsKey) ? .on : .off
        submenu.addItem(alerts)

        let macStats = NSMenuItem(title: MenuPresentation.settingsActionTitles[2],
                                  action: #selector(toggleMacStats), keyEquivalent: "")
        macStats.target = self
        macStats.state = SystemMenuController.isEnabled ? .on : .off
        submenu.addItem(macStats)

        submenu.addItem(.separator())
        let updates = NSMenuItem(title: MenuPresentation.settingsActionTitles[3],
                                 action: #selector(checkUpdates), keyEquivalent: "")
        updates.target = self
        submenu.addItem(updates)
        return submenu
    }

    private func accountSubmenu(_ account: Account) -> NSMenu {
        // Детали окон живут в этом же сабменю (выбор владельца 12.07: «выпадает
        // справа, как Rename/Re-login/Remove», а не системным тултипом).
        // ⚠️ Никакого delegate/menuNeedsUpdate: мутация состава в момент показа
        // ломает высоту окна сабменю; свежесть обеспечивает menuWillOpen.
        let sub = NSMenu()
        populateAccountSubmenu(sub, account: account)
        return sub
    }

    private func populateAccountSubmenu(_ sub: NSMenu, account: Account) {
        sub.removeAllItems()
        addAccountDetails(sub, account: account)
        let rename = NSMenuItem(title: "Rename…", action: #selector(renameAccount(_:)), keyEquivalent: "")
        rename.target = self; rename.representedObject = account.id
        sub.addItem(rename)
        let renewal = NSMenuItem(title: "Set Renewal Date…", action: #selector(setRenewalDate(_:)), keyEquivalent: "")
        renewal.target = self; renewal.representedObject = account.id
        sub.addItem(renewal)
        if AccountActionPolicy.provider(for: account.kind)?.canReconnect == true {
            let relogin = NSMenuItem(title: "Sign in again…", action: #selector(reloginAccount(_:)), keyEquivalent: "")
            relogin.target = self; relogin.representedObject = account.id
            sub.addItem(relogin)
        }
        sub.addItem(.separator())
        let remove = NSMenuItem(title: "Remove Account…", action: #selector(removeAccount(_:)), keyEquivalent: "")
        remove.target = self; remove.representedObject = account.id
        sub.addItem(remove)
    }

    /// Информационные пункты сабменю: без action (не кликаются), но с
    /// attributedTitle — иначе autoenablesItems глушит их в один серый и
    /// детали нечитаемы (фидбэк владельца 12.07: «неконтрастно»).
    private func addAccountDetails(_ sub: NSMenu, account: Account) {
        // Шапка ВСЕГДА начинается с identity аккаунта (фидбэк 12.07: «аккаунт
        // не во всех моделях виден» — после дедупа email==имя оставалось голое
        // «Claude Code»). Identity — контрастная, сервис · тариф — вторичным.
        let identity = AccountRowView.resolvedName(name: account.name, email: account.email)
        sub.addItem(infoItem(identity, color: .labelColor, semiboldPrefix: identity))
        let service: String
        switch account.kind {
        case .claudeMain, .claudeOAuth: service = "Claude Code"
        case .codex, .codexOAuth: service = "Codex"
        case .grok: service = "Grok"
        case .google: service = "Google Antigravity"
        }
        sub.addItem(infoItem(account.plan.map { "\(service) · \($0)" } ?? service, color: .secondaryLabelColor))
        let now = Date()
        if let line = MenuPresentation.renewalLine(renewsOn: account.renewsOn, now: now) {
            let calendar = Calendar.current
            let passed = account.renewsOn.map {
                calendar.startOfDay(for: $0) < calendar.startOfDay(for: now)
            } ?? false
            sub.addItem(infoItem(line, color: passed ? .systemOrange : .secondaryLabelColor))
        }
        sub.addItem(.separator())

        switch poller.state(for: account.id) {
        case .pending:
            addStatusLines(sub, state: .pending)
            sub.addItem(.separator())
        case .failed(let badge):
            addStatusLines(sub, state: .failed(badge: badge))
            sub.addItem(.separator())
        case .ok(let usage, let fetchedAt):
            addUsageDetails(sub, usage: usage)
            addStatusLines(sub, state: .ok(usage, fetchedAt: fetchedAt))
            sub.addItem(.separator())
        case .stale(let usage, let fetchedAt, let badge):
            addUsageDetails(sub, usage: usage)
            addStatusLines(sub, state: .stale(usage, fetchedAt: fetchedAt, badge: badge))
            sub.addItem(.separator())
        }
    }

    private func addUsageDetails(_ sub: NSMenu, usage: Usage) {
        guard usage.statusMessage == nil else { return }
        if let details = usage.details, !details.isEmpty {
            for detail in details {
                let five = detail.fiveHour.map { "\(displayPercent($0.utilization))%" } ?? "—"
                let seven = detail.sevenDay.map { "\(displayPercent($0.utilization))%" } ?? "—"
                sub.addItem(infoItem("\(detail.name) 5H · \(five) · 7D · \(seven)",
                                     color: .labelColor, semiboldPrefix: detail.name))
            }
            return
        }
        addWindowDetails(sub, title: "5-hour window", window: usage.fiveHour)
        addWindowDetails(sub, title: "Weekly window", window: usage.sevenDay)
        for limit in usage.scoped {
            addWindowDetails(sub, title: MenuPresentation.scopedTitle(limit), window: limit.window)
        }
    }

    private func addStatusLines(_ sub: NSMenu, state: AccountState) {
        let lines = MenuPresentation.statusLines(for: state)
        let isWarning: Bool
        switch state {
        case .failed, .stale: isWarning = true
        case .pending, .ok: isWarning = false
        }
        for (index, line) in lines.enumerated() {
            let warningTitle = isWarning && index == 0 ? "⚠ \(line)" : line
            sub.addItem(infoItem(warningTitle,
                                 color: isWarning && index == 0 ? .asbWarn : .secondaryLabelColor))
        }
    }

    /// Одно окно = одна строка: «5-hour window — 51% · resets Mo 00:59 (in 1 hour)»
    /// (название semibold, хвост со сбросом — вторичным). Прогноз — отдельной
    /// оранжевой строкой сразу под своим окном.
    private func addWindowDetails(_ sub: NSMenu, title: String, window: UsageWindow?) {
        let detail = AccountRowView.windowDetail(title: title, window: window)
        let font = NSFont.menuFont(ofSize: 0)
        let line = NSMutableAttributedString(
            string: detail.summary,
            attributes: [.foregroundColor: NSColor.labelColor, .font: font])
        line.addAttribute(.font, value: NSFont.systemFont(ofSize: font.pointSize, weight: .semibold),
                          range: NSRange(location: 0, length: title.utf16.count))
        if let reset = detail.reset {
            line.append(NSAttributedString(
                string: " · \(reset)",
                attributes: [.foregroundColor: NSColor.secondaryLabelColor, .font: font]))
        }
        let item = NSMenuItem(title: detail.summary, action: nil, keyEquivalent: "")
        item.attributedTitle = line
        sub.addItem(item)
        if let forecast = detail.forecast {
            sub.addItem(infoItem(forecast, color: .asbWarn))
        }
    }

    private func infoItem(_ text: String, color: NSColor, semiboldPrefix: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        let font = NSFont.menuFont(ofSize: 0)
        let attributed = NSMutableAttributedString(
            string: text, attributes: [.foregroundColor: color, .font: font])
        if let prefix = semiboldPrefix, text.hasPrefix(prefix) {
            let bold = NSFont.systemFont(ofSize: font.pointSize, weight: .semibold)
            attributed.addAttribute(.font, value: bold, range: NSRange(location: 0, length: prefix.utf16.count))
        }
        item.attributedTitle = attributed
        return item
    }

    private func render() {
        if menuIsOpen {
            refreshRowsInPlace()
        } else {
            rebuildMenu()
        }
        renderIcon()
    }

    /// Обновляет открытое меню без removeAllItems: та же геометрия, свежие данные.
    private func refreshRowsInPlace() {
        for item in menu.items {
            guard let id = item.representedObject as? UUID,
                  let account = store.accounts.first(where: { $0.id == id }),
                  let host = item.view as? NSHostingView<AccountRowView> else { continue }
            let accessibilityTitle = MenuPresentation.accessibilityTitle(
                account: account, state: poller.state(for: id))
            host.rootView = AccountRowView(name: account.name, state: poller.state(for: id),
                                           kind: account.kind, email: account.email, plan: account.plan,
                                           accessibilityTitle: accessibilityTitle,
                                           // Ширину открытого меню не трогаем: чип, которому
                                           // не хватило места, появится после пересборки
                                           // в menuDidClose.
                                           maxScopedChips: MenuRowFactory.scopedChipsFitting(
                                               width: host.frame.width))
            item.title = accessibilityTitle
        }
    }

    private func renderIcon() {
        let states = store.accounts.map { poller.state(for: $0.id) }
        statusItem.button?.image = IconRenderer.image(levels: IconRenderer.barLevels(states))
        statusItem.button?.toolTip = tooltip()
    }

    private func tooltip() -> String {
        let parts = store.accounts.compactMap { account -> String? in
            let pct: Int
            switch poller.state(for: account.id) {
            case .ok(let usage, _), .stale(let usage, _, _):
                guard usage.statusMessage == nil else { return nil }
                pct = displayPercent(usage.worstUtilization)
            case .failed, .pending: return nil   // skip accounts with no data
            }
            let label = (Account.isGenericPlaceholderName(account.name) ? account.email : nil) ?? account.name
            return "\(label) \(pct)%"
        }
        return parts.joined(separator: " · ")
    }

    // MARK: actions
    @objc private func addAccount() {
        let alert = NSAlert()
        alert.messageText = "Add Account"
        alert.informativeText = "Choose a provider. AI Status Bar keeps existing CLI and app sessions unchanged."
        let chooser = AccountProviderChooserView(providers: AccountProvider.all)
        alert.accessoryView = chooser
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn,
              let provider = chooser.selectedProvider else { return }
        let result = provider.add(to: store) { [weak self] in self?.render() }
        if result == .alreadyExists {
            let duplicate = NSAlert()
            duplicate.messageText = "\(provider.label) is already added"
            duplicate.informativeText = "AI Status Bar keeps one local \(provider.label) quota row."
            duplicate.addButton(withTitle: "OK")
            duplicate.runModal()
        }
    }
    @objc private func toggleLogin() {
        let svc = SMAppService.mainApp
        do { svc.status == .enabled ? try svc.unregister() : try svc.register() }
        catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Couldn't change Launch at Login"
            alert.informativeText = error.localizedDescription
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
        rebuildMenu()
    }
    private static let usageAlertsKey = "usageAlertsEnabled"
    @objc private func toggleUsageAlerts() {
        let defaults = UserDefaults.standard
        let newValue = !defaults.bool(forKey: Self.usageAlertsKey)
        defaults.set(newValue, forKey: Self.usageAlertsKey)
        if newValue { Notifier.requestAuthorization() }
        rebuildMenu()
    }
    @objc private func toggleMacStats() {
        let enabled = !SystemMenuController.isEnabled
        UserDefaults.standard.set(enabled, forKey: SystemMenuController.enabledKey)
        enabled ? system.start() : system.stop()
        rebuildMenu()
    }
    @objc private func checkUpdates() { Updates.check(announce: true) }
    @objc private func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(nil)
    }
    @objc private func renameAccount(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let account = store.accounts.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = "Rename Account"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.stringValue = account.name
        alert.accessoryView = field
        alert.addButton(withTitle: "Rename"); alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn, !field.stringValue.isEmpty {
            store.rename(id: id, to: field.stringValue)
            render()
        }
    }
    @objc private func setRenewalDate(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let account = store.accounts.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = "Set Renewal Date"
        alert.informativeText = "When does this subscription renew? Providers don't report it, so the date is kept only on this Mac."
        let picker = NSDatePicker(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        picker.datePickerStyle = .textFieldAndStepper
        picker.datePickerElements = .yearMonthDay
        let now = Date()
        picker.dateValue = account.renewsOn
            ?? Calendar.current.date(byAdding: .day, value: 30, to: now)
            ?? now
        alert.accessoryView = picker
        alert.addButton(withTitle: "Save"); alert.addButton(withTitle: "Cancel")
        if account.renewsOn != nil { alert.addButton(withTitle: "Clear") }
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            store.setRenewal(id: id, Calendar.current.startOfDay(for: picker.dateValue))
            render()
        case .alertThirdButtonReturn:
            store.setRenewal(id: id, nil)
            render()
        default:
            break
        }
    }
    @objc private func reloginAccount(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let account = store.accounts.first(where: { $0.id == id }) else { return }
        let onDone: () -> Void = { [weak self] in
            self?.render()
        }
        guard let provider = AccountActionPolicy.provider(for: account.kind),
              provider.canReconnect else { return }
        provider.reconnect(store: store, accountID: id, onDone: onDone)
    }
    @objc private func removeAccount(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID,
              let account = store.accounts.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Remove \(AccountRowView.resolvedName(name: account.name, email: account.email))?"
        alert.informativeText = "AI Status Bar will stop monitoring this account. Your CLI accounts stay unchanged."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        store.remove(id: id)
        render()
    }
}

@MainActor
private final class AccountProviderChooserView: NSView {
    private let providers: [AccountProvider]
    private let popup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let descriptionField = NSTextField(wrappingLabelWithString: "")

    var selectedProvider: AccountProvider? {
        guard providers.indices.contains(popup.indexOfSelectedItem) else { return nil }
        return providers[popup.indexOfSelectedItem]
    }

    init(providers: [AccountProvider]) {
        self.providers = providers
        super.init(frame: NSRect(x: 0, y: 0, width: 340, height: 72))
        popup.frame = NSRect(x: 0, y: 46, width: 340, height: 26)
        popup.addItems(withTitles: providers.map(\.label))
        popup.target = self
        popup.action = #selector(selectionChanged)
        descriptionField.frame = NSRect(x: 2, y: 0, width: 336, height: 40)
        descriptionField.textColor = .secondaryLabelColor
        addSubview(popup)
        addSubview(descriptionField)
        selectionChanged()
    }

    required init?(coder: NSCoder) { nil }

    @objc private func selectionChanged() {
        descriptionField.stringValue = selectedProvider?.sourceDescription ?? ""
    }
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.run()
