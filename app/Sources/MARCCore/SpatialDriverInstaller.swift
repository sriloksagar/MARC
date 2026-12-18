import Foundation
import CoreAudio

public struct DriverInstallResult: Sendable {
    public let success: Bool
    public let message: String
}

/// Manages installation and CoreAudio detection of the bundled `MARCAudio.driver` HAL loopback plug-in.
public enum SpatialDriverInstaller {
    public static let driverUID = "MARC-Spatial-Audio-Driver"
    public static let driverBundleName = "MARCAudio.driver"
    public static let halDirectoryPath = "/Library/Audio/Plug-Ins/HAL"
    public static let installedDriverPath = "/Library/Audio/Plug-Ins/HAL/MARCAudio.driver"

    public static var isInstalledOnDisk: Bool {
        FileManager.default.fileExists(atPath: installedDriverPath)
    }

    public static var installedDriverVersion: Int {
        bundleVersion(at: URL(fileURLWithPath: installedDriverPath))
    }

    public static var bundledDriverVersion: Int {
        guard let url = bundledDriverURL() else { return 0 }
        return bundleVersion(at: url)
    }

    public static var isDriverUpdateAvailable: Bool {
        isInstalledOnDisk && bundledDriverVersion > installedDriverVersion
    }

    private static func bundleVersion(at bundleURL: URL) -> Int {
        let plistURL = bundleURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let verStr = dict["CFBundleVersion"] as? String,
              let ver = Int(verStr) else {
            return isInstalledOnDisk && bundleURL.path == installedDriverPath ? 1 : 0
        }
        return ver
    }

    public static func virtualDeviceID(coreAudio: CoreAudioController) -> AudioDeviceID? {
        coreAudio.allOutputDevices().first(where: { $0.uid == driverUID })?.id
    }

    public static func bundledDriverURL() -> URL? {
        if let resURL = Bundle.main.resourceURL?.appendingPathComponent(driverBundleName),
           FileManager.default.fileExists(atPath: resURL.path) {
            return resURL
        }
        let execRelative = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/\(driverBundleName)")
        if FileManager.default.fileExists(atPath: execRelative.path) {
            return execRelative
        }
        let repoFallback = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("build/\(driverBundleName)")
        if FileManager.default.fileExists(atPath: repoFallback.path) {
            return repoFallback
        }
        return nil
    }

    /// Prompts once for macOS administrator credentials to install `MARCAudio.driver` into `/Library/Audio/Plug-Ins/HAL/`
    /// and restarts `coreaudiod` so `MARC Spatial Audio` becomes active immediately.
    public static func installWithAdminPrompt() async -> DriverInstallResult {
        guard let srcURL = bundledDriverURL() else {
            return DriverInstallResult(
                success: false,
                message: "Bundled MARCAudio.driver not found inside MARC.app."
            )
        }

        let escapedSrc = srcURL.path.replacingOccurrences(of: "'", with: "'\\''")
        let escapedDst = installedDriverPath.replacingOccurrences(of: "'", with: "'\\''")
        let shellCmd = """
        mkdir -p '\(halDirectoryPath)' && \
        rm -rf '\(escapedDst)' && \
        cp -R '\(escapedSrc)' '\(escapedDst)' && \
        xattr -cr '\(escapedDst)' && \
        chown -R root:wheel '\(escapedDst)' && \
        chmod -R 755 '\(escapedDst)' && \
        killall -9 coreaudiod || true
        """

        let scriptResult = await runPrivilegedShell(shellCmd)
        if !scriptResult.success {
            return scriptResult
        }

        // Wait briefly for coreaudiod to relaunch and publish MARCAudio.driver
        let controller = CoreAudioController()
        for _ in 0..<15 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if virtualDeviceID(coreAudio: controller) != nil {
                return DriverInstallResult(
                    success: true,
                    message: "MARC Spatial Audio driver installed and active."
                )
            }
        }

        return DriverInstallResult(
            success: isInstalledOnDisk,
            message: isInstalledOnDisk
                ? "Driver copied; wait a moment or click Detect Audio Outputs if CoreAudio is still reloading."
                : "Installation completed, but virtual device did not appear."
        )
    }

    public static func uninstallWithAdminPrompt() async -> DriverInstallResult {
        let escapedDst = installedDriverPath.replacingOccurrences(of: "'", with: "'\\''")
        let shellCmd = "rm -rf '\(escapedDst)' && killall -9 coreaudiod || true"
        let result = await runPrivilegedShell(shellCmd)
        if result.success {
            try? await Task.sleep(nanoseconds: 800_000_000)
            return DriverInstallResult(success: true, message: "MARC Spatial Audio driver removed.")
        }
        return result
    }

    private static func runPrivilegedShell(_ command: String) async -> DriverInstallResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let escapedForAppleScript = command
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                let appleScriptSource = "do shell script \"\(escapedForAppleScript)\" with administrator privileges"
                var errorInfo: NSDictionary?
                let script = NSAppleScript(source: appleScriptSource)
                let output = script?.executeAndReturnError(&errorInfo)
                if output != nil && errorInfo == nil {
                    continuation.resume(returning: DriverInstallResult(success: true, message: "OK"))
                } else {
                    let msg = (errorInfo?[NSAppleScript.errorMessage] as? String)
                        ?? "Administrator authorization cancelled or failed."
                    continuation.resume(returning: DriverInstallResult(success: false, message: msg))
                }
            }
        }
    }
}
