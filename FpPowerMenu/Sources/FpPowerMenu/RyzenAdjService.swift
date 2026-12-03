import Foundation

/// RyzenAdj 温控 / 功率档位服务。
/// 复用本机已有的四档脚本（脚本内部用 sudo -S + ~/.ryzen/password.txt 提权，
/// 普通用户即可触发，不弹系统授权框）。
public enum RyzenAdjService {
    public enum Profile: String, CaseIterable, Identifiable {
        case auto, silent60, endurance55, performance85, turbo86

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .auto: return "自适应调度（推荐）"
            case .silent60: return "静音 60℃"
            case .endurance55: return "续航 55℃"
            case .performance85: return "性能 85℃"
            case .turbo86: return "Turbo 95℃（45W 满功耗）"
            }
        }

        public var detail: String {
            switch self {
            case .auto: return "按 CPU 占用在 Idle/Medium/High/Turbo 四级间自动切换"
            case .silent60: return "tctl 60℃ · STAPM 15W · Fast 18W · VRM 35A"
            case .endurance55: return "tctl 55℃ · STAPM 12W · Fast 12W · VRM 30A"
            case .performance85: return "tctl 85℃ · STAPM 25W · Fast 30W · VRM 45A"
            case .turbo86: return "tctl 95℃ · STAPM 45W · Fast 54W · VRM 60A（满功耗，手动锁定，自适应让位）"
            }
        }

        public var script: String {
            switch self {
            case .auto: return "run_ryzenadj_autoscale.sh"
            case .silent60: return "run_ryzenadj_performance60.sh"
            case .endurance55: return "run_ryzenadj_endurance.sh"
            case .performance85: return "run_ryzenadj_performance.sh"
            case .turbo86: return "run_ryzenadj_turbo.sh"
            }
        }
    }

    private static var stateDir: String {
        "\(NSHomeDirectory())/Library/Application Support/ryzenadj-macos"
    }
    private static var scriptsDir: String {
        "\(NSHomeDirectory())/Documents/codex/scripts"
    }

    /// 读取当前档位（依据 active-profile / active-args，逻辑与 RyzenAdjMenu 一致）。
    public static func currentProfile() -> Profile {
        let prof = readText("\(stateDir)/active-profile")
        let args = readText("\(stateDir)/active-args")
        if prof.hasPrefix("autoscale") { return .auto }
        if args.contains("tctl-temp=60") { return .silent60 }
        if args.contains("tctl-temp=55") { return .endurance55 }
        if args.contains("tctl-temp=95") { return .turbo86 }
        if args.contains("tctl-temp=85") { return .performance85 }
        return .auto
    }

    public static func currentArgs() -> String { readText("\(stateDir)/active-args") }

    /// 当前 SMU 实时读数（用 zenmaster 读，脚本已封装提权）。
    public static func readStatus() -> String {
        let task = Process()
        task.launchPath = "/bin/zsh"
        task.arguments = ["\(scriptsDir)/show_ryzenadj_status.sh"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        do { try task.run() } catch { return "读取失败：\(error.localizedDescription)" }
        task.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// 切换档位。脚本自带提权，不改系统授权框。
    @discardableResult
    public static func apply(_ profile: Profile) -> Bool {
        let path = "\(scriptsDir)/\(profile.script)"
        guard FileManager.default.isExecutableFile(atPath: path) else { return false }
        let task = Process()
        task.launchPath = "/bin/zsh"
        task.arguments = [path]
        do { try task.run() } catch { return false }
        task.waitUntilExit()
        return task.terminationStatus == 0
    }

    private static func readText(_ path: String) -> String {
        guard let s = try? String(contentsOfFile: path, encoding: .utf8) else { return "" }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
