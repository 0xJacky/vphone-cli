import Foundation

// MARK: - VPhoneGuestLaunchError

public enum VPhoneGuestLaunchError: Error, CustomStringConvertible {
    case missingCompanion(name: String, expectedAt: URL)
    case missingEntitlements(guest: URL)

    public var description: String {
        switch self {
        case let .missingCompanion(name, url):
            """
            \(name) not found at \(url.path). The app bundle is incomplete. Rebuild the VPhone scheme in Xcode.
            """

        case let .missingEntitlements(guest):
            """
            \(guest.lastPathComponent) at \(guest.path) is missing the public com.apple.security.hypervisor entitlement.
            Rebuild the VPhone scheme in Xcode (or run `make -C VPhoneHypervisor`) to sign this binary.
            """
        }
    }
}

// MARK: - VPhoneGuestLaunchPlanner

/// Decides, once, whether a guest can be started at all, then hands out the
/// concrete command for each boot.
///
/// The guest runs in `vphone-hv`, which carries the public
/// `com.apple.security.hypervisor` entitlement and nothing else; `vphone-cli`
/// carries none. A `vphone-hv` that is missing, or was rebuilt without its
/// signature (`swift test -c release` can replace a signed binary with its
/// linker-signed build, which answers `--help` but cannot create a VM), is
/// reported here, before anything boots.
///
/// It is a value rather than a set of static calls because `vm create` boots
/// the guest more than once, and checking the binary once per boot would be
/// wasteful.
public struct VPhoneGuestLaunchPlanner: Sendable {
    /// The VM process, shipped beside `vphone-cli`.
    public static let executableName = "vphone-hv"
    /// Companion application bundle relative to `VPhone.bundle/Contents`.
    public static let hostAppRelativePath = "Helpers/VPhone.app"
    /// Responsible host helper executable relative to `VPhone.app`.
    public static let hostExecutableRelativePath = "Contents/MacOS/vphone-host"

    /// The guest binary. Host preflight checks this, because this is the
    /// binary that has to carry the entitlement.
    public let guestExecutable: URL

    /// Companion `Contents/Helpers/VPhone.app` bundle, if shipped beside
    /// `guestExecutable` with an executable `vphone-host`.
    public let hostAppURL: URL?

    /// Companion `Contents/Helpers/VPhone.app/Contents/MacOS/vphone-host`
    /// executable, if present.
    public let hostExecutable: URL?

    public init() throws {
        try self.init(executable: VPhoneResources.siblingExecutable(Self.executableName))
    }

    /// Use a trusted file URL for `vphone-hv` when it lives outside the
    /// caller's executable directory. The same entitlement check applies.
    /// `hostApp` names the companion `VPhone.app`; nil looks beside the bundle.
    public init(executable: URL, hostApp: URL? = nil) throws {
        guard executable.isFileURL, FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw VPhoneGuestLaunchError.missingCompanion(
                name: Self.executableName,
                expectedAt: executable,
            )
        }
        guard try Self.hasHypervisorEntitlement(executable) else {
            throw VPhoneGuestLaunchError.missingEntitlements(guest: executable)
        }
        guestExecutable = executable

        let candidateApp: URL?
        if let hostApp {
            candidateApp = hostApp
        } else if executable.deletingLastPathComponent().lastPathComponent == "MacOS" {
            candidateApp = executable
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent(Self.hostAppRelativePath, isDirectory: true)
        } else {
            candidateApp = nil
        }

        if let candidateApp {
            let candidateExecutable = candidateApp
                .appendingPathComponent(Self.hostExecutableRelativePath)
            let candidateBundleID = Bundle(url: candidateApp)?.bundleIdentifier
                ?? VPhoneProcessResponsibility.hostBundleIdentifier
            if candidateBundleID == VPhoneProcessResponsibility.hostBundleIdentifier,
               FileManager.default.isExecutableFile(atPath: candidateExecutable.path)
            {
                hostAppURL = candidateApp.standardizedFileURL
                hostExecutable = candidateExecutable.standardizedFileURL
            } else {
                hostAppURL = nil
                hostExecutable = nil
            }
        } else {
            hostAppURL = nil
            hostExecutable = nil
        }
    }

    /// The command to spawn for one boot.
    public func plan(_ arguments: [String]) -> (executable: URL, arguments: [String]) {
        (guestExecutable, arguments)
    }

    /// Executable and responsibility-disclaim policy for launching the guest VM.
    /// When the current process (or a bare launchd shell) is responsible for
    /// itself and the bundle includes `Contents/Helpers/VPhone.app`, registers
    /// `VPhone.app` with LaunchServices and launches `vphone-host` disclaimed
    /// so macOS attributes TCC and Local Network permissions to the app bundle
    /// (`com.vphone.bundle.host`) across bundle upgrades.
    public func resolvedLaunchTarget(
        adoptingHostApp: Bool = VPhoneProcessResponsibility.shouldAdoptHostApp(),
    ) -> (executable: URL, disclaim: Bool) {
        if adoptingHostApp, let hostAppURL, let hostExecutable {
            VPhoneProcessResponsibility.registerHostApp(hostAppURL)
            return (hostExecutable, true)
        }
        return (guestExecutable, false)
    }

    /// Run a guest to completion and return its exit status.
    ///
    /// stdio is inherited so the guest's serial output streams straight to the
    /// terminal, and the child is placed in the terminal's foreground group so
    /// that Ctrl-C behaves normally.
    @discardableResult
    public func run(
        _ arguments: [String],
        cwd: URL? = nil,
        inheritedFileDescriptors: [Int32] = [],
    ) throws -> Int32 {
        let (_, args) = plan(arguments)
        let target = resolvedLaunchTarget()
        return try VPhoneProcessRunner.runForeground(
            target.executable,
            args,
            cwd: cwd,
            inheritedFileDescriptors: inheritedFileDescriptors,
            disclaim: target.disclaim,
        )
    }

    // MARK: - Signature

    private static func hasHypervisorEntitlement(_ binary: URL) throws -> Bool {
        let result = try VPhoneProcessRunner.runCapturing(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            ["-d", "--entitlements", "-", "--xml", binary.path],
        )
        guard result.succeeded,
              let plist = try? PropertyListSerialization.propertyList(
                  from: Data(result.stdout.utf8),
                  format: nil,
              ) as? [String: Any]
        else { return false }
        return plist["com.apple.security.hypervisor"] as? Bool == true
    }
}
