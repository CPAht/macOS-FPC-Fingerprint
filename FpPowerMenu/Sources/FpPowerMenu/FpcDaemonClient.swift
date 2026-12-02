import Foundation

/// 连接本机 root 指纹守护进程 fpcd 的轻量客户端。
///
/// fpcd 监听 /var/run/fpcd.sock（root:staff 0660），机主用户可直接连接。
/// 所有特权操作都已经在 daemon 里完成，这里只发文本命令、读一行应答。
/// 协议：请求一行 "\n" 结尾，应答一行 "OK <payload>" 或 "FAIL <reason>"。
/// 字段用 "|" 分隔、记录用 ";;"、大段用 "##"。

public enum FpcDaemonError: LocalizedError {
    case cannotConnect(String)
    case noResponse
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .cannotConnect(let p): return "无法连接指纹守护进程：\(p)"
        case .noResponse: return "指纹守护进程无应答"
        case .failed(let r): return r
        }
    }
}

public final class FpcDaemonClient {
    public static let shared = FpcDaemonClient()
    public init() {}

    /// 默认 socket 路径，可用 FPC_SOCK 环境变量覆盖（与 fpcd 一致）。
    public var socketPath: String {
        ProcessInfo.processInfo.environment["FPC_SOCK"] ?? "/var/run/fpcd.sock"
    }

    /// 发送一条命令并读回一整行应答（原始字符串，含 OK/FAIL 前缀）。
    /// 慢命令（CLEAN/KESP/ACPI）给足超时，UI 侧应在后台线程调用。
    public func send(_ command: String, timeout: TimeInterval = 45) throws -> String {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw FpcDaemonError.cannotConnect("socket() 失败") }
        defer { close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = socketPath
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard path.utf8.count < maxLen else { throw FpcDaemonError.cannotConnect("路径过长") }
        path.withCString { src in
            withUnsafeMutablePointer(to: &addr.sun_path) { dst in
                dst.withMemoryRebound(to: CChar.self, capacity: maxLen) { p in
                    strncpy(p, src, maxLen - 1)
                }
            }
        }
        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connected = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, addrLen)
            }
        }
        guard connected == 0 else {
            throw FpcDaemonError.cannotConnect("\(path)（errno=\(errno)）")
        }

        // 读超时
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        withUnsafePointer(to: &tv) { p in
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, p, socklen_t(MemoryLayout<timeval>.size))
        }

        let line = command.hasSuffix("\n") ? command : command + "\n"
        let written = line.withCString { write(fd, $0, strlen($0)) }
        guard written == line.utf8.count else { throw FpcDaemonError.noResponse }

        // 单行应答可能超过一次 recv，循环读到 '\n'。
        var buf = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            if n <= 0 { break }
            buf.append(contentsOf: chunk[0..<n])
            if chunk[0..<n].contains(0x0A) { break }
        }
        guard let text = String(data: buf, encoding: .utf8), !text.isEmpty else {
            throw FpcDaemonError.noResponse
        }
        let result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.hasPrefix("FAIL") {
            throw FpcDaemonError.failed(result)
        }
        return result
    }

    /// 发 SYS 命令，返回去掉 "OK " 前缀的 payload。
    @discardableResult
    public func sys(_ command: String, timeout: TimeInterval = 45) throws -> String {
        let raw = try send("SYS \(command)", timeout: timeout)
        if raw == "OK" { return "" }
        if raw.hasPrefix("OK ") { return String(raw.dropFirst(3)) }
        return raw
    }

    /// 把 "a|1;;b|2" 解析成字段字典数组。
    public static func parseRecords(_ payload: String) -> [[String: String]] {
        payload.components(separatedBy: ";;").compactMap { record in
            guard !record.isEmpty else { return nil }
            var d: [String: String] = [:]
            let parts = record.components(separatedBy: "|")
            var i = 0
            while i + 1 < parts.count {
                d[parts[i]] = parts[i + 1]
                i += 2
            }
            return d.isEmpty ? nil : d
        }
    }

    /// 把转义过的文本还原（fpcd 会把换行写成 \\n）。
    public static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\t", with: "\t")
            .replacingOccurrences(of: "\\\\", with: "\\")
    }

    // MARK: - 指纹录入 / 认证

    public func ping() -> Bool { (try? send("PING", timeout: 3)) == "OK" }

    /// TPL_LIST 是 fpcd 的控制命令，不属于 SYS 子命令，必须直接发送。
    public func templateList() -> String { (try? send("TPL_LIST", timeout: 5)) ?? "" }

    public func enrollBegin(_ finger: Int) throws -> String { try send("ENROLL_BEGIN \(finger)") }
    public func record(_ timeout: Int = 20) throws -> String { try send("RECORD \(timeout)", timeout: TimeInterval(timeout + 10)) }
    public func enrollCommit(_ finger: Int) throws -> String { try send("ENROLL_COMMIT \(finger)") }
    public func enrollAbort() throws -> String { try send("ENROLL_ABORT") }
    public func deleteTemplates(_ finger: Int) throws -> String { try send("TPL_DEL \(finger)") }
}
