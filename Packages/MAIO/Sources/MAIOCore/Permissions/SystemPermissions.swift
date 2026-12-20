import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import MAIOKit

/// 系统权限（TCC）的检测与申请。
@MainActor
public final class SystemPermissions: PermissionService {
    public init() {}

    public func isGranted(_ permission: Permission) -> Bool {
        switch permission {
        case .accessibility: AXIsProcessTrusted()
        case .inputMonitoring: CGPreflightListenEventAccess()
        case .screenRecording: CGPreflightScreenCaptureAccess()
        case .microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        }
    }

    public func request(_ permission: Permission) {
        switch permission {
        case .accessibility:
            let key = "AXTrustedCheckOptionPrompt" // kAXTrustedCheckOptionPrompt
            _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
            openSystemSettings(for: permission)
        case .inputMonitoring:
            _ = CGRequestListenEventAccess()
            openSystemSettings(for: permission)
        case .screenRecording:
            _ = CGRequestScreenCaptureAccess()
            openSystemSettings(for: permission)
        case .microphone:
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { _ in }
            } else {
                openSystemSettings(for: permission)
            }
        }
    }

    public func openSystemSettings(for permission: Permission) {
        let anchor = switch permission {
        case .accessibility: "Privacy_Accessibility"
        case .inputMonitoring: "Privacy_ListenEvent"
        case .screenRecording: "Privacy_ScreenCapture"
        case .microphone: "Privacy_Microphone"
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}
