import AppKit

/// 退出 MAIO 一律走这里。
///
/// `applicationShouldTerminate` 返回 `.terminateLater`，在主线程上异步清理功能。如果 `terminate` 是在主队列的回调里
/// （`Task { @MainActor }`、`DispatchQueue.main`、信号源）调用的，AppKit 会在这个回调里开一个等待循环；主队列是串行的，
/// 清理任务排在后面永远执行不到，进程就卡住了。放到 run loop 的 block 里调用就没有这个问题。
@MainActor
public enum AppTermination {
    public static func request() {
        RunLoop.main.perform { NSApp.terminate(nil) }
    }

    /// 重启：先启动一个等待脚本（当前进程退出后再 `open` 本 App），再走正常退出流程（功能照常清理）。
    /// 脚本启动失败时不退出，返回错误。
    public static func restart() throws {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = [
            "-c", relaunchScript, "maio-restart",
            String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundleURL.path,
        ]
        try process.run()
        request()
    }

    /// $1 进程号  $2 App 路径。最多等 30 秒（和更新替换脚本一致），超时就不再打开，避免同时跑两个 MAIO。
    static let relaunchScript = """
    i=0
    while kill -0 "$1" 2>/dev/null; do
      i=$((i+1)); [ "$i" -gt 300 ] && exit 1
      sleep 0.1
    done
    open "$2"
    """
}
