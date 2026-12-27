import CoreServices
import Darwin
import Foundation

// MARK: - VPhoneProcessResponsibility

/// Inspects macOS process responsibility and decides whether `vphone-cli`
/// should hand guest launches to the bundled `Contents/Helpers/VPhone.app`
/// host application so TCC and Local Network privacy grants bind to a stable
/// LaunchServices-registered application bundle (`com.vphone.bundle.host`)
/// rather than each versioned `vphone-cli` executable path.
public enum VPhoneProcessResponsibility {
    /// Bundle identifier of `Contents/Helpers/VPhone.app`.
    public static let hostBundleIdentifier = "com.vphone.bundle.host"

    private typealias GetResponsiblePID = @convention(c) (pid_t) -> pid_t

    /// Shells commonly used as the top-level program of a launchd job when the
    /// script did not `exec` `vphone-cli`.
    private static let bareShellPaths: Set<String> = [
        "/bin/sh",
        "/bin/zsh",
        "/bin/bash",
        "/bin/dash",
    ]

    /// The PID macOS currently treats as responsible for `pid`, or nil if the
    /// private libSystem helper is unavailable or fails.
    public static func responsiblePID(of pid: pid_t = getpid()) -> pid_t? {
        guard let symbol = dlsym(dlopen(nil, RTLD_NOW), "responsibility_get_pid_responsible_for_pid") else {
            return nil
        }
        let fn = unsafeBitCast(symbol, to: GetResponsiblePID.self)
        let rpid = fn(pid)
        return rpid > 0 ? rpid : nil
    }

    /// True when `pid` has no enclosing responsible application (it is its own
    /// responsible process, or its responsible process is a bare system shell
    /// wrapper such as a launchd shell job) and should therefore adopt
    /// `Contents/Helpers/VPhone.app`.
    public static func shouldAdoptHostApp(for pid: pid_t = getpid()) -> Bool {
        guard let rpid = responsiblePID(of: pid) else { return false }
        return shouldAdoptHostApp(
            pid: pid,
            responsiblePID: rpid,
            responsibleExecutablePath: VPhoneProcessHolder.executablePath(of: rpid),
        )
    }

    /// Pure decision rule for `shouldAdoptHostApp`, exposed internally for unit
    /// tests.
    static func shouldAdoptHostApp(
        pid: pid_t,
        responsiblePID: pid_t,
        responsibleExecutablePath: String?,
    ) -> Bool {
        if responsiblePID == pid {
            return true
        }
        if let responsibleExecutablePath, bareShellPaths.contains(responsibleExecutablePath) {
            return true
        }
        return false
    }

    /// Registers `appURL` (typically `Contents/Helpers/VPhone.app`) with
    /// LaunchServices so `nehelper` and TCC can resolve its bundle metadata and
    /// Mach-O UUID across upgrades and reboots.
    @discardableResult
    public static func registerHostApp(_ appURL: URL) -> OSStatus {
        LSRegisterURL(appURL as CFURL, true)
    }
}
