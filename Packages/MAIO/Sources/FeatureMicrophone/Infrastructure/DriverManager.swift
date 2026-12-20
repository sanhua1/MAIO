import Foundation
import os

/// 内置虚拟麦克风 HAL 驱动（`MAIOAudio.driver`）的安装状态与生命周期管理。
public enum DriverStatus: Equatable, Sendable {
    /// 已安装且被 coreaudiod 正常加载
    case ready(version: String)
    /// 尚未安装到系统 HAL 目录
    case notInstalled
    /// 已安装旧版本，建议一键更新
    case needsUpdate(installed: String, bundled: String)
    /// 文件已在 HAL 目录但 CoreAudio 尚未激活（需重载 coreaudiod）
    case installedNeedsRestart
    /// 当前运行包内未找到 MAIOAudio.driver（例如测试环境）
    case bundleMissing

    public var isReady: Bool {
        if case .ready = self {
            return true
        }
        return false
    }
}

public enum DriverError: LocalizedError, Sendable {
    case bundleMissing
    case authorizationCancelled
    case scriptFailed(String)

    public var errorDescription: String? {
        switch self {
        case .bundleMissing: "未在应用包内找到内置虚拟麦克风驱动（MAIOAudio.driver）"
        case .authorizationCancelled: "已取消管理员授权"
        case let .scriptFailed(detail): "驱动操作失败：\(detail)"
        }
    }
}

public final class DriverManager: Sendable {
    public static let driverBundleName = "MAIOAudio.driver"
    public static let systemInstallDirectory = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL", isDirectory: true)

    private let catalog: AudioDeviceCatalog
    private let logger: Logger

    public init(catalog: AudioDeviceCatalog, logger: Logger) {
        self.catalog = catalog
        self.logger = logger
    }

    public var bundledDriverURL: URL? {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent(Self.driverBundleName, isDirectory: true),
              FileManager.default.fileExists(atPath: url.path)
        else { return nil }
        return url
    }

    public var installedDriverURL: URL {
        Self.systemInstallDirectory.appendingPathComponent(Self.driverBundleName, isDirectory: true)
    }

    public func currentStatus() -> DriverStatus {
        let bundledVersion = bundledDriverURL.flatMap { readBundleVersion(at: $0) }
        let installedExists = FileManager.default.fileExists(atPath: installedDriverURL.path)

        guard installedExists else {
            return bundledVersion == nil ? .bundleMissing : .notInstalled
        }

        let installedVersion = readBundleVersion(at: installedDriverURL) ?? "0"
        if let bundledVersion, compareVersions(installedVersion, bundledVersion) == .orderedAscending {
            return .needsUpdate(installed: installedVersion, bundled: bundledVersion)
        }

        let micLive = catalog.deviceID(forUID: AudioConstants.micDeviceUID) != nil
        let bridgeLive = catalog.deviceID(forUID: AudioConstants.bridgeDeviceUID) != nil
        if micLive, bridgeLive {
            return .ready(version: installedVersion)
        }
        return .installedNeedsRestart
    }

    /// 管理员授权一键安装或更新内置 HAL 驱动，并重启 coreaudiod 使之即时生效。
    public func installOrUpdate() async throws {
        guard let sourceURL = bundledDriverURL else {
            throw DriverError.bundleMissing
        }
        let src = shellQuote(sourceURL.path)
        let dst = shellQuote(installedDriverURL.path)
        let dir = shellQuote(Self.systemInstallDirectory.path)
        let cmd = """
        set -e
        mkdir -p \(dir)
        rm -rf \(dst)
        cp -R \(src) \(dst)
        chown -R root:wheel \(dst)
        chmod -R 755 \(dst)
        killall -9 coreaudiod || true
        """
        logger.info("准备安装内置虚拟麦克风驱动到 \(self.installedDriverURL.path)")
        try await runPrivilegedShell(
            cmd,
            prompt: "MAIO 需要管理员权限来安装「MAIO 麦克风」虚拟音频驱动（系统声音会短暂中断约 1 秒，无需重启电脑）。",
        )
        await waitForDriverReady()
    }

    /// 管理员授权一键卸载系统中的 MAIO 虚拟麦克风驱动。
    public func uninstall() async throws {
        let dst = shellQuote(installedDriverURL.path)
        let cmd = """
        set -e
        rm -rf \(dst)
        killall -9 coreaudiod || true
        """
        logger.info("准备卸载内置虚拟麦克风驱动 \(self.installedDriverURL.path)")
        try await runPrivilegedShell(
            cmd,
            prompt: "MAIO 需要管理员权限来卸载「MAIO 麦克风」虚拟音频驱动（系统声音会短暂中断约 1 秒）。",
        )
        try? await Task.sleep(for: .milliseconds(1500))
    }

    private func waitForDriverReady() async {
        for _ in 0 ..< 25 {
            if currentStatus().isReady {
                return
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    private func runPrivilegedShell(_ shellCommand: String, prompt: String) async throws {
        try await Task.detached(priority: .userInitiated) {
            let escapedCmd = shellCommand
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "\n", with: "; ")
            let escapedPrompt = prompt
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            let appleScript = "do shell script \"\(escapedCmd)\" with administrator privileges with prompt \"\(escapedPrompt)\""

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", appleScript]
            let errPipe = Pipe()
            process.standardError = errPipe
            try process.run()
            process.waitUntilExit()

            guard process.terminationStatus == 0 else {
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if errText.contains("-128") || errText.localizedCaseInsensitiveContains("cancel") {
                    throw DriverError.authorizationCancelled
                }
                throw DriverError.scriptFailed(errText.isEmpty ? "exit \(process.terminationStatus)" : errText)
            }
        }.value
    }

    private func readBundleVersion(at url: URL) -> String? {
        let plistURL = url.appendingPathComponent("Contents/Info.plist")
        guard let dict = NSDictionary(contentsOf: plistURL) else { return nil }
        return (dict["CFBundleVersion"] as? String) ?? (dict["CFBundleShortVersionString"] as? String)
    }

    private func compareVersions(_ a: String, _ b: String) -> ComparisonResult {
        a.compare(b, options: .numeric)
    }

    private func shellQuote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
