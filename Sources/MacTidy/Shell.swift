import Foundation

/// Chạy lệnh shell với PATH đầy đủ (app GUI không có PATH của Terminal).
enum Shell {
    static let envPath: String = {
        let home = NSHomeDirectory()
        var parts = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.orbstack/bin",
                     "\(home)/go/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        let fm = FileManager.default
        let nvm = "\(home)/.nvm/versions/node"
        if let vs = try? fm.contentsOfDirectory(atPath: nvm) {
            parts.insert(contentsOf: vs.sorted().reversed().map { "\(nvm)/\($0)/bin" }, at: 0)
        }
        let gvm = "\(home)/.gvm/gos"
        if let vs = try? fm.contentsOfDirectory(atPath: gvm) {
            parts.append(contentsOf: vs.sorted().reversed().map { "\(gvm)/\($0)/bin" })
        }
        return parts.joined(separator: ":")
    }()

    /// Chạy lệnh, tối đa `timeout` giây. Quá giờ thì dừng lệnh (cả các lệnh con) và trả về phần output đã có,
    /// status = -2. Nhờ vậy một lệnh bị treo (Docker tự khởi động, hộp thoại xin quyền của macOS chưa ai bấm...)
    /// không làm cả lần quét đứng mãi.
    @discardableResult
    /// `timeout: nil` = chờ tới khi xong. Dùng cho lệnh thực thi (xoá, cập nhật, bảo trì): dừng giữa chừng sẽ để lại việc dở dang.
    static func run(_ command: String, timeout: TimeInterval? = 60) -> (output: String, status: Int32) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-f", "-c", command]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = envPath
        env["LANG"] = "en_US.UTF-8"
        env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice

        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        let lock = NSLock()
        var data = Data()
        let eof = DispatchSemaphore(value: 0)
        out.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; eof.signal() } else { lock.lock(); data.append(d); lock.unlock() }
        }
        do { try p.run() } catch {
            out.fileHandleForReading.readabilityHandler = nil
            return ("", -1)
        }
        let started = Date()
        if done.wait(timeout: timeout.map { .now() + $0 } ?? .distantFuture) == .timedOut {
            // Dừng lệnh con trước (du, find... do zsh mở), rồi tới zsh
            let pid = p.processIdentifier
            let k = Process()
            k.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
            k.arguments = ["-KILL", "-P", "\(pid)"]
            try? k.run(); k.waitUntilExit()
            p.terminate()
            _ = done.wait(timeout: .now() + 2)
            out.fileHandleForReading.readabilityHandler = nil
            AppLog.write("timeout \(Int(timeout ?? 0))s: \(command.prefix(160))")
            lock.lock(); defer { lock.unlock() }
            return (String(decoding: data, as: UTF8.self), -2)
        }
        // Lệnh đã xong: chờ đọc nốt phần còn lại trong pipe. Không chờ quá 3 giây, vì một tiến trình con
        // chạy nền (ví dụ "lệnh &") có thể giữ pipe mở mãi.
        if eof.wait(timeout: .now() + 3) == .timedOut { out.fileHandleForReading.readabilityHandler = nil }
        let secs = Date().timeIntervalSince(started)
        if secs > 10 { AppLog.write(String(format: "slow %.0fs: %@", secs, String(command.prefix(160)))) }
        lock.lock(); defer { lock.unlock() }
        return (String(decoding: data, as: UTF8.self), p.terminationStatus)
    }

    static func has(_ tool: String) -> Bool { run("command -v \(tool)", timeout: 5).status == 0 }

    /// Tổng dung lượng (byte) của các đường dẫn, dùng du.
    static func size(of paths: [String], timeout: TimeInterval = 90) -> Int64 {
        // Không kiểm tra tồn tại bằng FileManager ở đây: với thư mục được macOS bảo vệ, lệnh đó có thể
        // bật hộp thoại xin quyền và đứng chờ mãi. Để du tự bỏ qua đường dẫn không có.
        let existing = paths
        guard !existing.isEmpty else { return 0 }
        let quoted = existing.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
        let out = run("du -sk \(quoted) 2>/dev/null | awk '{s+=$1} END{print s+0}'", timeout: timeout).output
        return (Int64(out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) * 1024
    }
}

/// Ghi log ra ~/Library/Logs/MacTidy.log để người dùng gửi kèm khi báo lỗi.
enum AppLog {
    private static let queue = DispatchQueue(label: "applog")
    static let path = NSHomeDirectory() + "/Library/Logs/MacTidy.log"

    static func write(_ s: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)\n"
        queue.async {
            if let h = FileHandle(forWritingAtPath: path) {
                h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
            } else {
                try? line.write(toFile: path, atomically: true, encoding: .utf8)
            }
        }
    }
}

private let gbFormatter: ByteCountFormatter = {
    let f = ByteCountFormatter(); f.countStyle = .file; f.allowedUnits = [.useGB]; return f
}()
private let mbFormatter: ByteCountFormatter = {
    let f = ByteCountFormatter(); f.countStyle = .file; f.allowedUnits = [.useMB, .useKB]; return f
}()

func fmtBytes(_ b: Int64) -> String {
    (b >= 1_000_000_000 ? gbFormatter : mbFormatter).string(fromByteCount: b)
}

func fmtGB(_ b: UInt64) -> String { String(format: "%.1f GB", Double(b) / 1_073_741_824) }

func fmtSpeed(_ bps: Double) -> String {
    if bps >= 1_000_000 { return String(format: "%.1f MB/s", bps / 1_000_000) }
    if bps >= 1_000 { return String(format: "%.0f KB/s", bps / 1_000) }
    return String(format: "%.0f B/s", bps)
}
