import AppKit
import SwiftUI
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var panel: NSWindow?

    private var fingerprintHeader: NSMenuItem!
    private var fingerprintStatus: NSMenuItem!
    private var profileItems: [RyzenAdjService.Profile: NSMenuItem] = [:]
    private var smuItem: NSMenuItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        registerLoginItemIfNeeded()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let url = Bundle.main.url(forResource: "MenuIcon", withExtension: "png"),
           let img = NSImage(contentsOf: url) {
            img.isTemplate = true
            img.size = NSSize(width: 20, height: 20)
            statusItem.button?.image = img
        } else if let img = NSImage(systemSymbolName: "touchid", accessibilityDescription: "指纹与电源") {
            img.isTemplate = true
            statusItem.button?.image = img
        } else {
            statusItem.button?.title = "指"
        }
        statusItem.button?.toolTip = "指纹 · 电源"
        menu.delegate = self
        statusItem.menu = menu
        buildMenu()
    }

    private func registerLoginItemIfNeeded() {
        guard #available(macOS 13.0, *) else { return }
        let service = SMAppService.mainApp
        guard service.status != .enabled else { return }
        do {
            try service.register()
        } catch {
            NSLog("登录项注册失败: \(error.localizedDescription)")
        }
    }

    private func buildMenu() {
        fingerprintHeader = NSMenuItem(title: "指纹", action: nil, keyEquivalent: "")
        fingerprintHeader.isEnabled = false
        menu.addItem(fingerprintHeader)

        fingerprintStatus = NSMenuItem(title: "指纹服务检测中…", action: nil, keyEquivalent: "")
        fingerprintStatus.isEnabled = false
        menu.addItem(fingerprintStatus)

        let enroll = NSMenuItem(title: "录入 / 管理指纹…", action: #selector(openEnrollment), keyEquivalent: "e")
        enroll.target = self
        menu.addItem(enroll)

        let verify = NSMenuItem(title: "验证一次（默认手指）", action: #selector(quickVerify), keyEquivalent: "v")
        verify.target = self
        menu.addItem(verify)

        menu.addItem(NSMenuItem.separator())

        let powerHeader = NSMenuItem(title: "电源管理（RyzenAdj）", action: nil, keyEquivalent: "")
        powerHeader.isEnabled = false
        menu.addItem(powerHeader)

        for p in RyzenAdjService.Profile.allCases {
            let item = NSMenuItem(title: p.title, action: #selector(selectProfile(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = p.rawValue
            item.toolTip = p.detail
            profileItems[p] = item
            menu.addItem(item)
        }

        menu.addItem(NSMenuItem.separator())

        smuItem = NSMenuItem(title: "查看 SMU 实时状态…", action: #selector(showSMU), keyEquivalent: "s")
        smuItem.target = self
        menu.addItem(smuItem)

        menu.addItem(NSMenuItem.separator())

        let about = NSMenuItem(title: "关于", action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(about)

        let quit = NSMenuItem(title: "退出", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
    }

    // MARK: - NSMenuDelegate
    func menuWillOpen(_ menu: NSMenu) {
        // 指纹状态
        let client = FpcDaemonClient.shared
        let online = client.ping()
        let raw = client.templateList()
        let body = raw.hasPrefix("OK ") ? String(raw.dropFirst(3)) : raw
        var total = 0
        for pair in body.split(separator: " ") {
            let kv = pair.split(separator: ":", maxSplits: 1)
            if kv.count == 2, let v = Int(kv[1]) { total += v }
        }
        fingerprintStatus.title = online ? "● 服务运行中 · \(total) 枚模板" : "○ 服务未连接"

        // 电源档位
        let cur = RyzenAdjService.currentProfile()
        for (p, item) in profileItems { item.state = (p == cur) ? .on : .off }
    }

    // MARK: - 指纹动作
    @objc private func openEnrollment() {
        if let panel = panel, panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let hosting = NSHostingView(rootView: EnrollmentPanel())
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 560),
                         styleMask: [.titled, .closable, .miniaturizable],
                         backing: .buffered, defer: false)
        w.title = "指纹管理"
        w.contentView = hosting
        w.center()
        w.isReleasedWhenClosed = false
        panel = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    @objc private func quickVerify() {
        DispatchQueue.global(qos: .userInitiated).async {
            let client = FpcDaemonClient.shared
            do {
                let sample = try client.send("SAMPLE 20", timeout: 30)
                var result = sample
                if let path = sample.split(separator: " ").dropFirst().first {
                    result = try client.send("VERIFY \(path) 0")
                }
                DispatchQueue.main.async { self.alert("指纹验证", result) }
            } catch {
                DispatchQueue.main.async { self.alert("指纹验证失败", error.localizedDescription) }
            }
        }
    }

    // MARK: - 电源动作
    @objc private func selectProfile(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let p = RyzenAdjService.Profile(rawValue: raw) else { return }
        let ok = RyzenAdjService.apply(p)
        DispatchQueue.main.async {
            if ok { self.alert("电源档位已切换", "已切换到：\(p.title)\n\(p.detail)") }
            else { self.alert("切换失败", "无法执行脚本：\(p.script)\n请确认 ~/.ryzen/password.txt 与脚本存在。") }
        }
    }

    @objc private func showSMU() {
        DispatchQueue.global(qos: .userInitiated).async {
            let text = RyzenAdjService.readStatus()
            DispatchQueue.main.async { self.alert("SMU 实时状态", text.isEmpty ? "无输出" : text) }
        }
    }

    @objc private func showAbout() {
        alert("指纹 · 电源", """
        轻量菜单栏工具，仅含两个模块：
        • FPC1022 指纹录入 / 验证 / 模板管理
        • RyzenAdj 四档电源管理

        依赖本机已有的 root 守护进程 fpcd 与 RyzenAdj 脚本，
        本 App 不提权、不弹密码框。
        """)
    }

    @objc private func quit() { NSApp.terminate(nil) }

    private func alert(_ title: String, _ message: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = message
        a.alertStyle = .informational
        a.runModal()
    }
}
