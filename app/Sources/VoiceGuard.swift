import AppKit
import Darwin
import Foundation

/// 语音通道的所有权状态。
///
/// 这颗遥控器的语音键不走 HID report，而是走 BLE GATT 0x003F 的 indication，
/// 由系统蓝牙日志旁路还原。任何其它 App 一旦订阅这条 GATT 通道，本 App 就
/// 收不到语音键。这里把“谁在占用、监听是否还活着”做成显式状态。
enum VoiceGuardState: String {
    case controlled
    case compromised
    case monitorDown
    case waiting

    var title: String {
        switch self {
        case .controlled: return "语音通道由本 App 独占"
        case .compromised: return "语音通道被其它进程占用"
        case .monitorDown: return "语音监听未运行"
        case .waiting: return "映射服务未启动"
        }
    }

    var detail: String {
        switch self {
        case .controlled:
            return "0x003F 监听正常，语音键会触发 Fn；麦克风桥由本 App 统一管控。"
        case .compromised:
            return "检测到 Meso 等进程持有蓝牙语音通道，语音键很可能没有反应。立即强制释放。"
        case .monitorDown:
            return "系统蓝牙日志监听已停止，按语音键不会触发 Fn。重启监听即可恢复。"
        case .waiting:
            return "启动映射服务后，本 App 才会接管语音键与遥控器麦克风。"
        }
    }

    var menuIcon: String {
        switch self {
        case .controlled: return "checkmark.shield.fill"
        case .compromised: return "exclamationmark.shield.fill"
        case .monitorDown: return "xmark.shield.fill"
        case .waiting: return "shield"
        }
    }
}

struct VoiceCompetitor: Identifiable, Hashable {
    let pid: pid_t
    let name: String
    let bundleID: String?
    let path: String

    var id: pid_t { pid }

    var detail: String {
        var parts = ["PID \(pid)"]
        if let bundleID, !bundleID.isEmpty { parts.append(bundleID) }
        if !path.isEmpty { parts.append(path) }
        return parts.joined(separator: " · ")
    }
}

enum VoiceGuard {
    /// 目前已知会订阅同一颗遥控器语音通道的进程。
    /// 只做定向清理，绝不按进程名通配杀系统进程。
    static let mesoBundleIDs: Set<String> = ["ac.meso.app", "com.meso.app"]
    static let mesoAgentLabels = ["ac.meso.app.agent"]

    static func scan() -> [VoiceCompetitor] {
        var byPID: [pid_t: VoiceCompetitor] = [:]

        for app in NSWorkspace.shared.runningApplications {
            let pid = app.processIdentifier
            guard pid > 0, pid != getpid() else { continue }
            let name = app.localizedName ?? app.executableURL?.lastPathComponent ?? ""
            let bundleID = app.bundleIdentifier
            let path = app.bundleURL?.path ?? app.executableURL?.path ?? ""
            guard isMeso(name: name, bundleID: bundleID, path: path) else { continue }
            byPID[pid] = VoiceCompetitor(pid: pid, name: name, bundleID: bundleID, path: path)
        }

        // LSUIElement / 后台 helper 不一定出现在 runningApplications 里，补扫 ps。
        //
        // 不用 `comm` 列：新版 macOS 的 ps 在 stdout 是 pipe 时会把 comm 列
        // 算成 0 宽，命令成功但输出为空。args 列稳定且包含完整可执行路径。
        let ps = run("/bin/ps", ["-axo", "pid=,args="])
        for line in ps.output.split(separator: "\n") {
            let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2, let pid = pid_t(parts[0]), pid != getpid() else { continue }
            if byPID[pid] != nil { continue }
            let args = String(parts[1])
            let executable = args.split(separator: " ").first.map(String.init) ?? ""
            guard isMesoProcess(comm: executable, args: args) else { continue }
            let name = (executable as NSString).lastPathComponent
            byPID[pid] = VoiceCompetitor(pid: pid, name: name, bundleID: nil, path: args)
        }

        return byPID.values.sorted { $0.pid < $1.pid }
    }

    /// 先礼后兵：SIGTERM，短暂等待后再 SIGKILL。返回进程是否确实已退出。
    @discardableResult
    static func terminate(_ competitor: VoiceCompetitor) -> Bool {
        let pid = competitor.pid
        guard pid > 0, pid != getpid() else { return false }

        if let app = NSRunningApplication(processIdentifier: pid) {
            _ = app.terminate()
            for _ in 0..<8 {
                usleep(100_000)
                if app.isTerminated { return true }
            }
            _ = app.forceTerminate()
            for _ in 0..<8 {
                usleep(100_000)
                if app.isTerminated { return true }
            }
            return app.isTerminated
        }

        kill(pid, SIGTERM)
        for _ in 0..<8 {
            usleep(100_000)
            if kill(pid, 0) != 0 { return true }
        }
        kill(pid, SIGKILL)
        for _ in 0..<8 {
            usleep(100_000)
            if kill(pid, 0) != 0 { return true }
        }
        return kill(pid, 0) != 0
    }

    /// 结束 Meso 的用户级登录项，避免它被 launchd 立刻拉起。
    /// MesoHelper 是 root LaunchDaemon：如果它由系统加载，App 无权 bootout，
    /// 只能由用户在 Meso 设置里关闭；这里只负责用户级 agent。
    static func disableMesoAgents() -> String {
        let uid = getuid()
        var messages: [String] = []
        for label in mesoAgentLabels {
            _ = run("/bin/launchctl", ["bootout", "gui/\(uid)/\(label)"])
            let disabled = run("/bin/launchctl", ["disable", "gui/\(uid)/\(label)"])
            messages.append(disabled.status == 0 ? "\(label) 已禁用" : "\(label) 禁用失败")
        }
        return messages.joined(separator: "；")
    }

    static func restartBridge() -> String {
        let uid = getuid()
        let label = "gui/\(uid)/com.gvtv.remote-mic"
        var result = run("/bin/launchctl", ["kickstart", "-k", label])
        if result.status != 0 {
            let plist = ("~/Library/LaunchAgents/com.gvtv.remote-mic.plist" as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: plist) {
                _ = run("/bin/launchctl", ["bootout", label])
                result = run("/bin/launchctl", ["bootstrap", "gui/\(uid)", plist])
            }
        }
        if result.status == 0 {
            return "麦克风桥已重启"
        }
        return "麦克风桥未运行（可稍后重试）"
    }

    private static func isMeso(name: String, bundleID: String?, path: String) -> Bool {
        let lowerName = name.lowercased()
        if let bundleID, mesoBundleIDs.contains(bundleID.lowercased()) { return true }
        if lowerName == "meso" || lowerName == "mesohelper" { return true }
        let haystack = "\(bundleID ?? "") \(path)".lowercased()
        return haystack.contains("/meso.app/") || haystack.contains("mesohelper")
    }

    private static func isMesoProcess(comm: String, args: String) -> Bool {
        // 只看可执行路径，不看整条 argv：否则 `bash -c "...Meso.app..."` 这类
        // 仅提到 Meso 的 shell 也会被误判成占用者。
        let lowerComm = (comm as NSString).lastPathComponent.lowercased()
        if lowerComm == "meso" || lowerComm == "mesohelper" { return true }
        let haystack = comm.lowercased()
        return haystack.contains("/meso.app/") || haystack.contains("mesohelper")
    }

    @discardableResult
    static func run(_ path: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            // 必须先读干 pipe 再 waitUntilExit：ps 的输出可能超过 pipe 缓冲区，
            // 反过来会死锁（Process 等退出，子进程等缓冲区腾空）。
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let output = String(data: data, encoding: .utf8) ?? ""
            return (process.terminationStatus, output.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            return (-1, error.localizedDescription)
        }
    }
}

/// 通过 IOBluetooth 私有偏好接口开关蓝牙。
/// 只在用户点击“强制释放”且勾选“重置蓝牙”时调用，避免无谓断开耳机。
enum BluetoothPower {
    private typealias GetPower = @convention(c) () -> Int32
    private typealias SetPower = @convention(c) (Int32) -> Void

    static func setPowered(_ on: Bool) -> Bool {
        guard let handle = dlopen("/System/Library/Frameworks/IOBluetooth.framework/IOBluetooth", RTLD_LAZY),
              let getSymbol = dlsym(handle, "IOBluetoothPreferenceGetControllerPowerState"),
              let setSymbol = dlsym(handle, "IOBluetoothPreferenceSetControllerPowerState") else {
            return false
        }
        defer { dlclose(handle) }

        let getPower = unsafeBitCast(getSymbol, to: GetPower.self)
        let setPower = unsafeBitCast(setSymbol, to: SetPower.self)
        let target: Int32 = on ? 1 : 0
        setPower(target)
        for _ in 0..<25 {
            usleep(200_000)
            if getPower() == target { return true }
        }
        return getPower() == target
    }
}
