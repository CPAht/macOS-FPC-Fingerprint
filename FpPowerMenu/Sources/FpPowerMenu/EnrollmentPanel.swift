import SwiftUI

/// 指纹录入面板：选择手指 → 多次轻触 → 采帧入库。
/// 全部通过 root fpcd 的 Unix socket，本 App 不需要提权。
struct EnrollmentPanel: View {
    @StateObject private var session = FingerprintSession()
    @State private var selectedFinger = 1
    @State private var log: [String] = []
    @Environment(\.dismiss) private var dismiss

    private let fingers = [
        (1, "左手拇指"), (2, "左手食指"), (3, "左手中指"), (4, "左手无名指"), (5, "左手小指"),
        (6, "右手拇指"), (7, "右手食指"), (8, "右手中指"), (9, "右手无名指"), (10, "右手小指"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: session.online ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundColor(session.online ? .green : .red)
                Text(session.online ? "指纹服务运行中" : "指纹服务未连接")
                    .font(.headline)
                Spacer()
                Button("刷新") { session.refresh() }
            }

            Text("选择手指").font(.subheadline)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 6) {
                ForEach(fingers, id: \.0) { id, name in
                    Button {
                        selectedFinger = id
                    } label: {
                        VStack(spacing: 2) {
                            Image(systemName: "touchid").font(.title3)
                            Text(name).font(.caption2)
                            Text(session.count(for: id)).font(.caption2).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity).padding(6)
                        .background(selectedFinger == id ? Color.accentColor.opacity(0.2) : Color.secondary.opacity(0.08))
                        .cornerRadius(6)
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 8) {
                Button { Task { await enroll(finger: selectedFinger) } } label: {
                    Label("开始录入（5 次）", systemImage: "plus.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(session.busy || !session.online)

                Button("验证一次") { Task { await verify(finger: selectedFinger) } }
                    .buttonStyle(.bordered).disabled(session.busy || !session.online)

                Button("删除本指模板") { Task { await delete(finger: selectedFinger) } }
                    .buttonStyle(.bordered).disabled(session.busy || !session.online)

                Spacer()
                if session.busy { ProgressView().scaleEffect(0.7) }
            }

            Text("同一根手指、同一角度轻触；采满 5 帧自动入库，失败自动重试（最多 10 次）。")
                .font(.caption).foregroundStyle(.secondary)

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(log, id: \.self) { line in
                        Text(line).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 150)
            .border(Color.secondary.opacity(0.2))

            HStack {
                Button("清空日志") { log = [] }
                Spacer()
                Button("关闭") { dismiss() }
            }
        }
        .padding(16)
        .frame(width: 520, height: 560)
        .task { session.refresh() }
    }

    private func append(_ s: String) { log.append(s); if log.count > 200 { log.removeFirst() } }

    private func enroll(finger: Int) async {
        let name = fingers.first { $0.0 == finger }?.1 ?? ""
        session.busy = true; defer { session.busy = false }
        append("== 开始录入：\(name) ==")
        do {
            let client = FpcDaemonClient.shared
            append("ENROLL_BEGIN → \(try client.enrollBegin(finger))")
            var good = 0
            for i in 1...10 {
                append("第 \(i) 次（已成功 \(good)/5）：请按手指…")
                let r = try await Task.detached(priority: .userInitiated) {
                    try FpcDaemonClient.shared.record(20)
                }.value
                append("  \(r)")
                if r.hasPrefix("OK") { good += 1 }
                else { append("  这一帧没采好，保持位置与角度，再按一次（不影响已采帧）") }
                if good >= 5 { append("已采满 5 帧，正在入库…"); break }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
            if good >= 3 {
                append("ENROLL_COMMIT → \(try client.enrollCommit(finger))")
            } else {
                _ = try? client.enrollAbort()
                append("本次只采到 \(good) 帧（至少 3 帧），已取消。")
            }
        } catch { append("错误：\(error.localizedDescription)") }
        session.refresh()
    }

    private func verify(finger: Int) async {
        session.busy = true; defer { session.busy = false }
        append("== 验证一次 ==")
        do {
            let sample = try await Task.detached(priority: .userInitiated) {
                try FpcDaemonClient.shared.send("SAMPLE 20", timeout: 30)
            }.value
            append("SAMPLE → \(sample)")
            if let path = sample.split(separator: " ").dropFirst().first {
                append("VERIFY → \(try FpcDaemonClient.shared.send("VERIFY \(path) \(finger)"))")
            }
        } catch { append("错误：\(error.localizedDescription)") }
    }

    private func delete(finger: Int) async {
        session.busy = true; defer { session.busy = false }
        do {
            append("TPL_DEL \(finger) → \(try FpcDaemonClient.shared.send("TPL_DEL \(finger)"))")
        } catch { append("错误：\(error.localizedDescription)") }
        session.refresh()
    }
}

/// 指纹会话状态
public final class FingerprintSession: ObservableObject {
    @Published public var online = false
    @Published public var busy = false
    @Published private var counts: [Int: Int] = [:]

    public init() {}

    public func refresh() {
        let client = FpcDaemonClient.shared
        online = client.ping()
        let raw = client.templateList()
        let body = raw.hasPrefix("OK ") ? String(raw.dropFirst(3)) : raw
        counts = [:]
        for pair in body.split(separator: " ") {
            let kv = pair.split(separator: ":", maxSplits: 1)
            if kv.count == 2, let k = Int(kv[0]), let v = Int(kv[1]) { counts[k] = v }
        }
    }

    public func count(for finger: Int) -> String { counts[finger].map { "\($0) 枚" } ?? "—" }
}
