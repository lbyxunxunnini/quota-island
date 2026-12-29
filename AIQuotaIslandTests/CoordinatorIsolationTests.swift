import AppKit
import XCTest
@testable import AIQuotaIsland

private final class InMemoryCredentials {
    var values: [UUID: KeychainStore.Credentials] = [:]
    var vault: CredentialVault {
        CredentialVault(read: { self.values[$0.id] ?? KeychainStore.Credentials() },
                        write: { self.values[$1] = $0 }, remove: { self.values[$0] = nil })
    }
}

final class CoordinatorIsolationTests: XCTestCase {
    private static func snapshot(_ config: ProviderConfig, amount: Double) -> QuotaSnapshot {
        var result = QuotaSnapshot(provider: config.provider, windows: [], totalQuota: nil,
                                   resetCredits: nil, fetchedAt: Date())
        result.balance = BalanceQuota(remaining: amount, currency: "USD")
        return result
    }

    @MainActor func testRejectedCredentialKeepsExistingSnapshotAndOtherInstance() async throws {
        let name = "AIQuotaIslandTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        let one = ProviderConfig(provider: .deepSeek)
        let two = ProviderConfig(provider: .deepSeek)
        settings.add(one); settings.add(two)
        let memory = InMemoryCredentials()
        memory.values[one.id] = .init(apiKey: "fixture-one")
        memory.values[two.id] = .init(apiKey: "fixture-two")
        let coordinator = QuotaCoordinator(settings: settings, query: { config, credentials in
            if credentials.apiKey == "fixture-rejected" { throw QuotaFailure.authentication("测试凭据拒绝") }
            return Self.snapshot(config, amount: 25)
        }, vault: memory.vault)
        await coordinator.refresh(one.id, force: true)
        do {
            try await coordinator.save(one, credentials: .init(apiKey: "fixture-rejected"))
            XCTFail("Invalid credentials must not be saved")
        } catch {}
        XCTAssertEqual(memory.values[one.id]?.apiKey, "fixture-one")
        XCTAssertEqual(memory.values[two.id]?.apiKey, "fixture-two")
        XCTAssertEqual(coordinator.states[one.id]?.snapshot?.balance?.remaining, 25)
        try await coordinator.save(one, credentials: .init(apiKey: "fixture-replacement"))
        XCTAssertEqual(memory.values[one.id]?.apiKey, "fixture-replacement")
        XCTAssertEqual(memory.values[two.id]?.apiKey, "fixture-two")
    }

    @MainActor func testOlderRefreshCannotOverwriteNewCredentialResult() async throws {
        let name = "AIQuotaIslandTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        let config = ProviderConfig(provider: .deepSeek)
        settings.add(config)
        let memory = InMemoryCredentials()
        memory.values[config.id] = .init(apiKey: "fixture-old")
        let coordinator = QuotaCoordinator(settings: settings, query: { config, credentials in
            if credentials.apiKey == "fixture-old" {
                try await Task.sleep(for: .milliseconds(200))
                return Self.snapshot(config, amount: 10)
            }
            return Self.snapshot(config, amount: 80)
        }, vault: memory.vault)
        let old = Task { await coordinator.refresh(config.id, force: true) }
        try await Task.sleep(for: .milliseconds(30))
        try await coordinator.save(config, credentials: .init(apiKey: "fixture-new"))
        await old.value
        XCTAssertEqual(coordinator.states[config.id]?.snapshot?.balance?.remaining, 80)
        XCTAssertEqual(memory.values[config.id]?.apiKey, "fixture-new")
    }

    @MainActor func testDeletingDuringValidationCannotResurrectInstanceOrCredential() async throws {
        let name = "AIQuotaIslandTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        let config = ProviderConfig(provider: .deepSeek)
        settings.add(config)
        let memory = InMemoryCredentials()
        let coordinator = QuotaCoordinator(settings: settings, query: { config, _ in
            try await Task.sleep(for: .milliseconds(150))
            return Self.snapshot(config, amount: 10)
        }, vault: memory.vault)
        let saving = Task { try await coordinator.save(config, credentials: .init(apiKey: "fixture-new")) }
        try await Task.sleep(for: .milliseconds(30))
        try coordinator.remove(config.id)
        do { try await saving.value; XCTFail("Deleted instance must not be restored") } catch {}
        XCTAssertNil(settings.config(config.id))
        XCTAssertNil(memory.values[config.id])
        XCTAssertNil(coordinator.states[config.id])
    }

    @MainActor func testAddingWhileOtherSettingsChangeDoesNotLoseValidation() async throws {
        let name = "AIQuotaIslandTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        let config = ProviderConfig(provider: .deepSeek)
        let memory = InMemoryCredentials()
        let coordinator = QuotaCoordinator(settings: settings, query: { config, _ in
            try await Task.sleep(for: .milliseconds(120))
            return Self.snapshot(config, amount: 10)
        }, vault: memory.vault)
        let saving = Task { try await coordinator.save(config, credentials: .init(apiKey: "fixture-new")) }
        try await Task.sleep(for: .milliseconds(30))
        settings.providers[0].remark = "测试"
        try await saving.value
        XCTAssertNotNil(settings.config(config.id))
        XCTAssertNotNil(memory.values[config.id])
    }

    @MainActor func testReorderingKeepsSnapshotAndIdentity() async throws {
        let name = "AIQuotaIslandTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        let first = ProviderConfig(provider: .deepSeek)
        let second = ProviderConfig(provider: .deepSeek)
        settings.add(first); settings.add(second)
        let memory = InMemoryCredentials()
        let coordinator = QuotaCoordinator(settings: settings, query: { config, _ in
            Self.snapshot(config, amount: 25)
        }, vault: memory.vault)
        await coordinator.refresh(first.id, force: true)
        settings.move(first.id, to: second.id)
        await Task.yield()
        await Task.yield()
        XCTAssertEqual(settings.providers.last?.id, first.id)
        XCTAssertEqual(coordinator.states[first.id]?.snapshot?.balance?.remaining, 25)
    }

    @MainActor func testChatGPTCanBeDeletedAndReaddedWithoutAnActiveLogin() async throws {
        let name = "AIQuotaIslandTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        let original = try XCTUnwrap(settings.providers.first)
        let other = ProviderConfig(provider: .commandCode)
        settings.add(other)
        let vault = CredentialVault(
            read: { _ in XCTFail("ChatGPT does not read the app vault"); return .init() },
            write: { _, _ in XCTFail("ChatGPT does not write the app vault") },
            remove: { _ in XCTFail("ChatGPT and the last instance do not remove app vault entries") }
        )
        let coordinator = QuotaCoordinator(settings: settings, query: { _, _ in
            throw QuotaFailure.authentication("测试账号未登录")
        }, vault: vault)

        try coordinator.remove(original.id)
        try coordinator.remove(other.id)
        XCTAssertEqual(AppSettings(defaults: defaults).providers.map(\.id), [other.id])
        XCTAssertNil(coordinator.states[original.id])

        let replacement = ProviderConfig(provider: .codex)
        try await coordinator.save(replacement, credentials: .init())
        do {
            try await coordinator.save(ProviderConfig(provider: .codex), credentials: .init())
            XCTFail("Only one ChatGPT instance can be saved")
        } catch let failure as QuotaFailure {
            XCTAssertEqual(failure.kind, .unavailable)
        }
        XCTAssertEqual(AppSettings(defaults: defaults).providers.map(\.id), [other.id, replacement.id])
    }
}

extension CoordinatorIsolationTests {
    @MainActor func testDesktopAndNotchSpaces() throws {
        let name = "AIQuotaIslandTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        settings.providers = [ProviderConfig(provider: .codex)]
        let windows = WindowCoordinator(coordinator: QuotaCoordinator(settings: settings))
        let existing = Set(NSApp.windows)
        windows.showInitialWindows()
        windows.openExpanded()
        let panels = NSApp.windows.filter { !existing.contains($0) && $0 is NSPanel && $0.isVisible }
        defer { panels.forEach { $0.orderOut(nil) } }
        let desktop = try XCTUnwrap(panels.first { $0.title == "AI 额度桌面面板" })
        XCTAssertTrue(desktop.isOnActiveSpace)
        XCTAssertFalse(desktop.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertFalse(desktop.collectionBehavior.contains(.moveToActiveSpace))
        let notch = panels.filter { $0.level.rawValue == NSWindow.Level.statusBar.rawValue + 1 }
        XCTAssertEqual(notch.count, 2)
        XCTAssertTrue(notch.contains { $0.title == "AI 额度刘海展开" })
        XCTAssertTrue(notch.allSatisfy { $0.collectionBehavior.contains(.canJoinAllSpaces) })
    }

    @MainActor func testMoveDesktopHere() async throws {
        let name = "AIQuotaIslandTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        settings.providers = [ProviderConfig(provider: .custom)]
        let windows = WindowCoordinator(coordinator: QuotaCoordinator(settings: settings))
        defer { windows.setDesktopVisible(false) }
        func visiblePanels() -> [NSWindow] {
            NSApp.windows.filter { $0.title == "AI 额度桌面面板" && $0.isVisible }
        }
        windows.setDesktopVisible(true)
        let original = try XCTUnwrap(visiblePanels().first)
        let frame = original.frame
        windows.moveDesktopHere()
        XCTAssertTrue(visiblePanels().first === original)
        settings.desktopVisible = false
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(visiblePanels().isEmpty)
        windows.moveDesktopHere()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(settings.desktopVisible)
        XCTAssertEqual(visiblePanels().count, 1)
        let moved = try XCTUnwrap(visiblePanels().first)
        XCTAssertFalse(moved === original)
        XCTAssertTrue(moved.isOnActiveSpace)
        XCTAssertFalse(moved.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertEqual(moved.frame, frame)
    }

    @MainActor func testDesktopDrag() async throws {
        try await verifyDesktopDrag([ProviderConfig(provider: .codex)], grabX: 30)
        try await verifyDesktopDrag([ProviderConfig(provider: .codex), ProviderConfig(provider: .custom)], grabX: 165)
        try await verifyDesktopDrag((0..<10).map { ProviderConfig(provider: .custom, name: "Test \($0)") }, grabX: 165)
    }

    @MainActor private func verifyDesktopDrag(_ providers: [ProviderConfig], grabX: CGFloat) async throws {
        let name = "AIQuotaIslandTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let settings = AppSettings(defaults: defaults)
        settings.providers = providers
        let coordinator = QuotaCoordinator(settings: settings, query: { config, _ in
            Self.snapshot(config, amount: 1)
        }, vault: InMemoryCredentials().vault)
        let windows = WindowCoordinator(coordinator: coordinator)
        let previous = UserDefaults.standard.object(forKey: "desktopOrigin")
        defer {
            windows.setDesktopVisible(false)
            UserDefaults.standard.set(previous, forKey: "desktopOrigin")
        }
        windows.setDesktopVisible(true)
        let panel = try XCTUnwrap(NSApp.windows.first { $0.title == "AI 额度桌面面板" && $0.isVisible })
        panel.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 100_000_000)
        let start = panel.frame.origin
        func send(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws {
            let point = NSPoint(x: x, y: panel.frame.height - y)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point,
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 1,
                clickCount: 1, pressure: 1))
            panel.sendEvent(event)
        }
        let width = panel.frame.width
        let height = panel.frame.height
        for (x, y) in [(grabX, 17.0), (grabX, 100), (width - 60, 90),
                       (width - 21, 18), (width - 20, height - 15), (60, height - 15)] {
            panel.setFrameOrigin(start)
            try send(.leftMouseDown, x, y)
            try send(.leftMouseDragged, x - 3, y)
            XCTAssertEqual(panel.frame.origin, start)
            try send(.leftMouseDragged, x - 20, y + 10)
            try send(.leftMouseDragged, x - 10, y + 5)
            try send(.leftMouseUp, x, y)
            XCTAssertEqual(panel.frame.origin, NSPoint(x: start.x - 30, y: start.y - 15))
            XCTAssertEqual(UserDefaults.standard.array(forKey: "desktopOrigin") as? [CGFloat],
                           [panel.frame.minX, panel.frame.minY])
            XCTAssertFalse(NSApp.windows.contains { $0.isVisible && $0.title == "AI 额度设置" })
        }
        if providers.count > 2 {
            func scrollView(in view: NSView) -> NSScrollView? {
                if let scroll = view as? NSScrollView { return scroll }
                for child in view.subviews {
                    if let scroll = scrollView(in: child) { return scroll }
                }
                return nil
            }
            let scroll = try XCTUnwrap(scrollView(in: try XCTUnwrap(panel.contentView)))
            let oldY = scroll.contentView.bounds.minY
            let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                                              wheelCount: 1, wheel1: -80, wheel2: 0, wheel3: 0))
            // sendEvent expects window-local coordinates. CGEvent uses a top-left origin.
            wheel.location = CGPoint(x: width / 2, y: NSScreen.screens[0].frame.maxY - height / 2)
            let origin = panel.frame.origin
            let e = try XCTUnwrap(NSEvent(cgEvent: wheel))
            panel.sendEvent(e)
            try await Task.sleep(nanoseconds: 150_000_000)
            XCTAssertNotEqual(scroll.contentView.bounds.minY, oldY)
            XCTAssertEqual(panel.frame.origin, origin)
        }
        if providers.count == 2 {
            try send(.leftMouseDown, width - 60, 90)
            try send(.leftMouseUp, width - 60, 90)
            let editor = try XCTUnwrap(NSApp.windows.first { $0.isVisible && $0.title.hasPrefix("编辑 ") })
            editor.close()
        }
        XCTAssertNil(coordinator.states[providers[0].id]?.snapshot)
        try send(.leftMouseDown, width - 20, height - 15)
        try send(.leftMouseUp, width - 20, height - 15)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNotNil(coordinator.states[providers[0].id]?.snapshot)
        try send(.leftMouseDown, width - 20, 18)
        try send(.leftMouseDragged, width - 21, 18)
        try send(.leftMouseUp, width - 21, 18)
        let settingsWindow = try XCTUnwrap(NSApp.windows.first { $0.isVisible && $0.title == "AI 额度设置" })
        settingsWindow.close()
    }
}

extension CoordinatorIsolationTests {
    func testUpdateLanguageAndFeed() throws {
        let base = try XCTUnwrap(URL(string: "https://example.org/releases/latest/download/appcast.xml"))
        for language in ["zh-Hans-CN", "zh-Hant-TW", "zh-HK", "zh"] {
            let localized = UpdateLanguage(preferred: language)
            XCTAssertEqual(localized.menuTitle, "检查更新…")
            XCTAssertEqual(localized.feedURL(base: base).absoluteString,
                           "https://example.org/releases/latest/download/appcast-zh.xml")
        }
        for language in ["en-US", "fr-FR", "ja-JP", nil] {
            let localized = UpdateLanguage(preferred: language)
            XCTAssertEqual(localized.menuTitle, "Check for Updates…")
            XCTAssertEqual(localized.feedURL(base: base), base)
        }
    }
}
