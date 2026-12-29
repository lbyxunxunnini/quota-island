import AppKit
import SwiftUI
import Sparkle

struct AIQuotaIslandApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("设置…") { appDelegate.showSettings() }
                        .keyboardShortcut(",", modifiers: .command)
                }
                CommandMenu("额度") {
                    Button("打开刘海详情") { appDelegate.openExpanded() }
                        .keyboardShortcut("o", modifiers: .command)
                    Button("显示 / 隐藏桌面面板") { appDelegate.toggleDesktop() }
                        .keyboardShortcut("d", modifiers: .command)
                    Button("移至当前桌面") { appDelegate.moveDesktopHere() }
                }
            }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, SPUUpdaterDelegate {
    private let updateLanguage = UpdateLanguage(preferred: Locale.preferredLanguages.first)

    private var coordinator: QuotaCoordinator?
    private var windows: WindowCoordinator?
    private var updater: SPUStandardUpdaterController?
    private var statusItem: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil { return }
        NSApp.setActivationPolicy(.accessory)
        let coordinator: QuotaCoordinator
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--demo") {
            coordinator = Self.makeDemoCoordinator()
        } else {
            coordinator = QuotaCoordinator()
        }
#else
        coordinator = QuotaCoordinator()
#endif
        self.coordinator = coordinator
        let windows = WindowCoordinator(coordinator: coordinator)
        self.windows = windows
        windows.showInitialWindows()
        coordinator.start()
        updater = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
        installStatusMenu()
    }

#if DEBUG
    private static func makeDemoCoordinator() -> QuotaCoordinator {
        let defaults = UserDefaults(suiteName: "local.aiquotaisland.demo")!
        defaults.removeObject(forKey: "providerConfigs")
        let settings = AppSettings(defaults: defaults)
        var chatGPT = ProviderConfig(provider: .codex,
                                     id: UUID(uuidString: "10000000-0000-0000-0000-000000000000")!)
        chatGPT.showInCompact = true
        var openCode = ProviderConfig(provider: .opencodeGo,
                                      id: UUID(uuidString: "10000000-0000-0000-0000-000000000001")!)
        openCode.showInCompact = false
        var commandCode = ProviderConfig(provider: .commandCode,
                                         id: UUID(uuidString: "10000000-0000-0000-0000-000000000002")!)
        commandCode.showInCompact = false
        settings.providers = [chatGPT, commandCode, openCode]
        settings.desktopVisible = true
        let vault = CredentialVault(read: { _ in KeychainStore.Credentials() },
                                    write: { _, _ in }, remove: { _ in })
        return QuotaCoordinator(settings: settings, query: { config, _ in
            QuotaSamples.snapshot(for: config, now: Date())
        }, vault: vault)
    }
#endif

    private func installStatusMenu() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "circle.hexagongrid.fill", accessibilityDescription: "AI 额度")
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "显示 / 隐藏桌面面板", action: #selector(toggleDesktop), keyEquivalent: "d"))
        menu.addItem(NSMenuItem(title: "移至当前桌面", action: #selector(moveDesktopHere), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "打开刘海详情", action: #selector(openExpanded), keyEquivalent: "o"))
        menu.addItem(NSMenuItem(title: "立即刷新", action: #selector(refresh), keyEquivalent: "r"))
        menu.addItem(NSMenuItem(title: "显示设置", action: #selector(showSettings), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: updateLanguage.menuTitle, action: #selector(checkForUpdates), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q"))
        for entry in menu.items { entry.target = self }
        item.menu = menu
        statusItem = item
    }

    nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        guard let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              let url = URL(string: feed) else { return nil }
        return updateLanguage.feedURL(base: url).absoluteString
    }

    @objc private func checkForUpdates() { updater?.checkForUpdates(nil) }
    @objc func toggleDesktop() { windows?.toggleDesktop() }
    @objc func moveDesktopHere() { windows?.moveDesktopHere() }
    @objc func openExpanded() { windows?.openExpanded() }
    @objc private func refresh() { Task { await coordinator?.refreshAll(force: true) } }
    @objc func showSettings() { windows?.showSettings() }
    @objc private func quit() { NSApp.terminate(nil) }
}

struct UpdateLanguage: Sendable {
    private let chinese: Bool

    init(preferred: String?) {
        chinese = Locale(identifier: preferred ?? "en").language.languageCode?.identifier == "zh"
    }

    var menuTitle: String { chinese ? "检查更新…" : "Check for Updates…" }

    func feedURL(base: URL) -> URL {
        chinese ? base.deletingLastPathComponent().appendingPathComponent("appcast-zh.xml") : base
    }
}
