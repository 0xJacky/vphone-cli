import Darwin
import Foundation
import Testing
@testable import VPhoneCoreKit

@Suite(.serialized)
struct HostResponsibilityTests {
    private static var repoRoot: URL {
        // VPhoneKit/VPhoneCoreKitTests/Process/HostResponsibilityTests.swift -> repo root
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static var hostHelperSource: URL {
        repoRoot.appendingPathComponent("VPhoneExecutable/VPhoneVirtualization/HostHelperProcess/vphone_host.c")
    }

    private static var hypervisorEntitlements: URL {
        repoRoot.appendingPathComponent("VPhoneHypervisor/entitlements.plist")
    }

    // MARK: - Policy

    @Test func `host app adoption policy matches headless and shell roots only`() {
        #expect(VPhoneProcessResponsibility.shouldAdoptHostApp(
            pid: 100,
            responsiblePID: 100,
            responsibleExecutablePath: "/Library/Application Support/telemetry-mac/vphone/Bundles/3.4.601/VPhone.bundle/Contents/MacOS/vphone-cli",
        ))
        for shell in ["/bin/sh", "/bin/zsh", "/bin/bash", "/bin/dash"] {
            #expect(VPhoneProcessResponsibility.shouldAdoptHostApp(
                pid: 100,
                responsiblePID: 50,
                responsibleExecutablePath: shell,
            ))
        }
        for enclosing in [
            "/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal",
            "/usr/libexec/sshd-session",
            "/Applications/vphone-launchpad.app/Contents/MacOS/vphone-launchpad-launcher",
            nil,
        ] {
            #expect(!VPhoneProcessResponsibility.shouldAdoptHostApp(
                pid: 100,
                responsiblePID: 50,
                responsibleExecutablePath: enclosing,
            ))
        }
    }

    // MARK: - Disclaim in runForeground

    @Test func `runForeground disclaim makes child responsible for itself`() throws {
        let dir = try makeTempDir("disclaim")
        defer { try? FileManager.default.removeItem(at: dir) }

        let probeSrc = dir.appendingPathComponent("probe.c")
        let probeBin = dir.appendingPathComponent("probe")
        let reportInherited = dir.appendingPathComponent("inherited.txt")
        let reportDisclaimed = dir.appendingPathComponent("disclaimed.txt")

        let source = #"""
        #include <dlfcn.h>
        #include <stdio.h>
        #include <unistd.h>
        typedef pid_t (*resp_fn)(pid_t);
        int main(int argc, char **argv) {
            if (argc < 2) return 2;
            resp_fn fn = (resp_fn)dlsym(RTLD_DEFAULT, "responsibility_get_pid_responsible_for_pid");
            pid_t self = getpid();
            pid_t rpid = fn ? fn(self) : -1;
            FILE *f = fopen(argv[1], "w");
            if (!f) return 3;
            fprintf(f, "%d %d\n", (int)self, (int)rpid);
            fclose(f);
            return 0;
        }
        """#
        try source.write(to: probeSrc, atomically: true, encoding: .utf8)
        try compileC(source: probeSrc, output: probeBin)

        let runnerResp = try #require(VPhoneProcessResponsibility.responsiblePID())

        let statusInherited = try VPhoneProcessRunner.runForeground(
            probeBin,
            [reportInherited.path],
            echo: false,
            disclaim: false,
        )
        #expect(statusInherited == 0)
        let inheritedParts = try String(contentsOf: reportInherited, encoding: .utf8)
            .split(whereSeparator: \.isWhitespace)
            .compactMap { pid_t($0) }
        #expect(inheritedParts.count == 2)
        #expect(inheritedParts[1] == runnerResp)

        let statusDisclaimed = try VPhoneProcessRunner.runForeground(
            probeBin,
            [reportDisclaimed.path],
            echo: false,
            disclaim: true,
        )
        #expect(statusDisclaimed == 0)
        let disclaimedParts = try String(contentsOf: reportDisclaimed, encoding: .utf8)
            .split(whereSeparator: \.isWhitespace)
            .compactMap { pid_t($0) }
        #expect(disclaimedParts.count == 2)
        #expect(disclaimedParts[0] == disclaimedParts[1])
    }

    // MARK: - vphone-host Deterministic UUID

    @Test func `vphone-host compiles with a deterministic non-zero LC_UUID across paths`() throws {
        let dir = try makeTempDir("host-uuid")
        defer { try? FileManager.default.removeItem(at: dir) }

        let binA = dir.appendingPathComponent("alpha/vphone-host")
        let binB = dir.appendingPathComponent("beta-longer-path/vphone-host")
        try FileManager.default.createDirectory(at: binA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: binB.deletingLastPathComponent(), withIntermediateDirectories: true)

        try compileHostHelper(output: binA)
        try compileHostHelper(output: binB)

        let uuidA = try machOUUID(of: binA)
        let uuidB = try machOUUID(of: binB)
        #expect(!uuidA.isEmpty)
        #expect(uuidA != "00000000-0000-0000-0000-000000000000")
        #expect(uuidA == uuidB)
    }

    // MARK: - End-to-End Responsibility, FD Inheritance, Signals, and Refusals

    @Test func `vphone-host adopts responsibility, forwards fds cleanly, and closes parent extra fds`() throws {
        let dir = try makeTempDir("host-e2e")
        defer { try? FileManager.default.removeItem(at: dir) }

        let layout = try stageFakeBundle(in: dir, hypervisorSource: #"""
        #include <dlfcn.h>
        #include <libproc.h>
        #include <limits.h>
        #include <stdio.h>
        #include <stdlib.h>
        #include <string.h>
        #include <unistd.h>
        typedef pid_t (*resp_fn)(pid_t);
        int main(int argc, char **argv) {
            if (argc < 5) return 2;
            const char *report = argv[3];
            int extra_fd = atoi(argv[4]);
            const char *msg = "hello-from-hv";
            if (write(extra_fd, msg, strlen(msg)) != (ssize_t)strlen(msg)) return 3;

            int needed = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, NULL, 0);
            struct proc_fdinfo *fds = needed > 0 ? malloc((size_t)needed + 16 * sizeof(*fds)) : NULL;
            int filled = fds ? proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, fds, needed + 16 * (int)sizeof(*fds)) : 0;
            int count = filled > 0 ? filled / (int)sizeof(*fds) : 0;

            resp_fn fn = (resp_fn)dlsym(RTLD_DEFAULT, "responsibility_get_pid_responsible_for_pid");
            pid_t rpid = fn ? fn(getpid()) : -1;
            char rpath[PROC_PIDPATHINFO_MAXSIZE] = {0};
            if (rpid > 0) proc_pidpath(rpid, rpath, sizeof(rpath));

            FILE *f = fopen(report, "w");
            if (!f) return 4;
            fprintf(f, "argv0=%s\n", argv[0]);
            fprintf(f, "argv1=%s\n", argv[1]);
            fprintf(f, "argv2=%s\n", argv[2]);
            fprintf(f, "ppid=%d\n", (int)getppid());
            fprintf(f, "rpid=%d\n", (int)rpid);
            fprintf(f, "rpath=%s\n", rpath);
            fprintf(f, "fds=");
            for (int i = 0; i < count; i++) {
                fprintf(f, "%s%d", i ? "," : "", fds[i].proc_fd);
            }
            fprintf(f, "\n");
            fclose(f);
            free(fds);

            // Close extra_fd and linger briefly; the reader must observe EOF
            // BEFORE this child exits, proving vphone-host closed its copy.
            close(extra_fd);
            usleep(250000);
            return 0;
        }
        """#, signHypervisorWithEntitlement: true)

        let planner = try VPhoneGuestLaunchPlanner(executable: layout.hvExecutable)
        #expect(planner.hostAppURL?.standardizedFileURL.path == layout.hostApp.standardizedFileURL.path)
        #expect(planner.hostExecutable?.standardizedFileURL.path == layout.hostExecutable.standardizedFileURL.path)

        let nonAdopting = planner.resolvedLaunchTarget(adoptingHostApp: false)
        #expect(nonAdopting.executable.standardizedFileURL.path == layout.hvExecutable.standardizedFileURL.path)
        #expect(!nonAdopting.disclaim)

        let adopting = planner.resolvedLaunchTarget(adoptingHostApp: true)
        #expect(adopting.executable.standardizedFileURL.path == layout.hostExecutable.standardizedFileURL.path)
        #expect(adopting.disclaim)

        var pipeFDs: [Int32] = [-1, -1]
        #expect(pipe(&pipeFDs) == 0)
        let readFD = pipeFDs[0]
        let writeFD = pipeFDs[1]
        _ = fcntl(readFD, F_SETFD, FD_CLOEXEC)

        let reportURL = dir.appendingPathComponent("report.txt")
        let readResultBox = PipeReadBox()
        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global().async {
            var data = Data()
            var buf = [UInt8](repeating: 0, count: 256)
            var closedParentWriteEnd = false
            while true {
                let n = read(readFD, &buf, buf.count)
                if n > 0 {
                    data.append(contentsOf: buf[0 ..< n])
                    // Once stubHV has written its payload, close the test
                    // process's copy of writeFD so EOF depends solely on
                    // stubHV and vphone-host having closed theirs.
                    if !closedParentWriteEnd, data.count >= "hello-from-hv".utf8.count {
                        close(writeFD)
                        closedParentWriteEnd = true
                    }
                } else {
                    break
                }
            }
            if !closedParentWriteEnd {
                close(writeFD)
            }
            close(readFD)
            readResultBox.finish(data: data, finishedAt: Date())
            readGroup.leave()
        }

        let startedAt = Date()
        let exitCode = try VPhoneProcessRunner.runForeground(
            adopting.executable,
            ["--config", "/tmp/x", reportURL.path, String(writeFD)],
            echo: false,
            inheritedFileDescriptors: [writeFD],
            disclaim: true,
        )
        let exitedAt = Date()
        readGroup.wait()

        #expect(exitCode == 0)
        let (pipeData, eofAt) = readResultBox.snapshot()
        #expect(String(decoding: pipeData, as: UTF8.self) == "hello-from-hv")
        #expect(eofAt != nil)
        // EOF must arrive before stubHV finished its 250ms linger (i.e. vphone-host did not keep writeFD open).
        if let eofAt {
            #expect(exitedAt.timeIntervalSince(eofAt) >= 0.1)
            #expect(eofAt.timeIntervalSince(startedAt) < 10)
        }

        let lines = try String(contentsOf: reportURL, encoding: .utf8)
            .split(separator: "\n")
            .reduce(into: [String: String]()) { acc, line in
                let parts = line.split(separator: "=", maxSplits: 1)
                if parts.count == 2 {
                    acc[String(parts[0])] = String(parts[1])
                }
            }

        var realHVBuf = [CChar](repeating: 0, count: Int(PATH_MAX))
        let realHVPath = try #require(realpath(layout.hvExecutable.path, &realHVBuf).map { String(cString: $0) })
        #expect(lines["argv0"] == realHVPath)
        #expect(lines["argv1"] == "--config")
        #expect(lines["argv2"] == "/tmp/x")
        #expect(lines["rpid"] == lines["ppid"])
        #expect(lines["rpath"]?.hasSuffix("/Contents/Helpers/VPhone.app/Contents/MacOS/vphone-host") == true)

        let seenFDs = Set((lines["fds"] ?? "").split(separator: ",").compactMap { Int32($0) })
        #expect(seenFDs == Set([0, 1, 2, writeFD]))
    }

    @Test func `vphone-host forwards SIGTERM exactly once and propagates exit and signal status`() throws {
        let dir = try makeTempDir("host-signals")
        defer { try? FileManager.default.removeItem(at: dir) }

        let readyFile = dir.appendingPathComponent("ready")
        let hostPIDFile = dir.appendingPathComponent("host.pid")

        let layout = try stageFakeBundle(in: dir, hypervisorSource: #"""
        #include <signal.h>
        #include <stdatomic.h>
        #include <stdio.h>
        #include <stdlib.h>
        #include <string.h>
        #include <unistd.h>
        static atomic_int term_count = 0;
        static void on_term(int sig) {
            (void)sig;
            atomic_fetch_add(&term_count, 1);
        }
        int main(int argc, char **argv) {
            if (argc >= 2 && strcmp(argv[1], "--kill-self") == 0) {
                kill(getpid(), SIGKILL);
                pause();
            }
            if (argc < 3) return 2;
            struct sigaction sa;
            memset(&sa, 0, sizeof(sa));
            sa.sa_handler = on_term;
            sigaction(SIGTERM, &sa, NULL);

            FILE *pf = fopen(argv[2], "w");
            if (pf) { fprintf(pf, "%d\n", (int)getppid()); fclose(pf); }
            FILE *rf = fopen(argv[1], "w");
            if (rf) { fprintf(rf, "ready\n"); fclose(rf); }

            for (int i = 0; i < 500 && atomic_load(&term_count) == 0; i++) {
                usleep(10000);
            }
            if (atomic_load(&term_count) == 0) return 88;
            usleep(150000);
            return atomic_load(&term_count) == 1 ? 42 : 99;
        }
        """#, signHypervisorWithEntitlement: true)

        // Wait for readyFile in background, then send kill(-host_pid, SIGTERM)
        // matching VPhoneProcessRunner.runForeground's group signal delivery.
        let sender = DispatchQueue.global()
        sender.async {
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline, !FileManager.default.fileExists(atPath: readyFile.path) {
                Thread.sleep(forTimeInterval: 0.01)
            }
            if let text = try? String(contentsOf: hostPIDFile, encoding: .utf8),
               let hostPID = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
               hostPID > 0
            {
                _ = kill(-hostPID, SIGTERM)
            }
        }

        let termStatus = try VPhoneProcessRunner.runForeground(
            layout.hostExecutable,
            [readyFile.path, hostPIDFile.path],
            echo: false,
            disclaim: true,
        )
        #expect(termStatus == 42)

        // Child killed by SIGKILL -> vphone-host propagates SIGKILL, which
        // runForeground returns as `SIGKILL` (status & 0x7f).
        let killStatus = try VPhoneProcessRunner.runForeground(
            layout.hostExecutable,
            ["--kill-self"],
            echo: false,
            disclaim: true,
        )
        #expect(killStatus == SIGKILL)
    }

    @Test func `vphone-host refuses bad location, symlinked hypervisor, and unentitled hypervisor`() throws {
        let dir = try makeTempDir("host-refusals")
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Wrong executable path (outside Contents/Helpers/VPhone.app/Contents/MacOS/vphone-host)
        let strayHost = dir.appendingPathComponent("stray-vphone-host")
        try compileHostHelper(output: strayHost)
        try codesign(strayHost, entitlements: nil)
        let strayRes = try VPhoneProcessRunner.runCapturing(strayHost, [])
        #expect(strayRes.exitCode == 77)

        // 2. Hypervisor missing com.apple.security.hypervisor entitlement
        let unentitledDir = dir.appendingPathComponent("unentitled")
        let unentitledLayout = try stageFakeBundle(
            in: unentitledDir,
            hypervisorSource: "int main(void) { return 0; }\n",
            signHypervisorWithEntitlement: false,
        )
        let unentitledRes = try VPhoneProcessRunner.runCapturing(unentitledLayout.hostExecutable, [])
        #expect(unentitledRes.exitCode == 77)

        // 3. Symlinked hypervisor pointing outside bundle
        let symlinkDir = dir.appendingPathComponent("symlinked")
        let symlinkLayout = try stageFakeBundle(
            in: symlinkDir,
            hypervisorSource: "int main(void) { return 0; }\n",
            signHypervisorWithEntitlement: true,
        )
        let outsideHV = symlinkDir.appendingPathComponent("outside-vphone-hv")
        try FileManager.default.moveItem(at: symlinkLayout.hvExecutable, to: outsideHV)
        try FileManager.default.createSymbolicLink(at: symlinkLayout.hvExecutable, withDestinationURL: outsideHV)
        let symlinkRes = try VPhoneProcessRunner.runCapturing(symlinkLayout.hostExecutable, [])
        #expect(symlinkRes.exitCode == 77)
    }

    // MARK: - Helpers

    private final class PipeReadBox: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private var finishedAt: Date?

        func finish(data: Data, finishedAt: Date) {
            lock.lock()
            self.data = data
            self.finishedAt = finishedAt
            lock.unlock()
        }

        func snapshot() -> (Data, Date?) {
            lock.lock()
            defer { lock.unlock() }
            return (data, finishedAt)
        }
    }

    private struct FakeBundleLayout {
        let bundle: URL
        let hvExecutable: URL
        let hostApp: URL
        let hostExecutable: URL
    }

    private func makeTempDir(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vphone-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func compileC(source: URL, output: URL, extraFlags: [String] = []) throws {
        let result = try VPhoneProcessRunner.runCapturing(
            URL(fileURLWithPath: "/usr/bin/xcrun"),
            ["--sdk", "macosx", "clang", "-arch", "arm64", "-O2", "-g0", "-std=c11", "-o", output.path, source.path] + extraFlags,
        )
        #expect(result.succeeded, "clang failed: \(result.stderr)")
    }

    private func compileHostHelper(output: URL) throws {
        try compileC(
            source: Self.hostHelperSource,
            output: output,
            extraFlags: [
                "-fno-common",
                "-Wall",
                "-Wextra",
                "-Werror",
                "-mmacosx-version-min=15.2",
                "-framework", "CoreFoundation",
                "-framework", "Security",
            ],
        )
    }

    private func codesign(_ target: URL, entitlements: URL?) throws {
        var args = ["--force", "--sign", "-"]
        if let entitlements {
            args += ["--entitlements", entitlements.path]
        }
        args.append(target.path)
        let result = try VPhoneProcessRunner.runCapturing(URL(fileURLWithPath: "/usr/bin/codesign"), args)
        #expect(result.succeeded, "codesign failed: \(result.stderr)")
    }

    private func machOUUID(of binary: URL) throws -> String {
        let result = try VPhoneProcessRunner.runCapturing(
            URL(fileURLWithPath: "/usr/bin/dwarfdump"),
            ["--uuid", binary.path],
        )
        #expect(result.succeeded, "dwarfdump failed: \(result.stderr)")
        for line in result.stdout.split(separator: "\n") where line.hasPrefix("UUID:") {
            let parts = line.split(whereSeparator: \.isWhitespace)
            if parts.count >= 2 {
                return String(parts[1])
            }
        }
        return ""
    }

    private func stageFakeBundle(
        in root: URL,
        hypervisorSource: String,
        signHypervisorWithEntitlement: Bool,
    ) throws -> FakeBundleLayout {
        let bundle = root.appendingPathComponent("VPhone.bundle", isDirectory: true)
        let macos = bundle.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let hostApp = bundle.appendingPathComponent("Contents/Helpers/VPhone.app", isDirectory: true)
        let hostMacOS = hostApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: hostMacOS, withIntermediateDirectories: true)

        let hostPlistSrc = Self.repoRoot.appendingPathComponent("VPhoneExecutable/VPhoneVirtualization/Resources/VPhoneHost.Info.plist")
        try FileManager.default.copyItem(
            at: hostPlistSrc,
            to: hostApp.appendingPathComponent("Contents/Info.plist"),
        )

        let hvSrc = root.appendingPathComponent("stub_hv.c")
        let hvBin = macos.appendingPathComponent("vphone-hv")
        try hypervisorSource.write(to: hvSrc, atomically: true, encoding: .utf8)
        try compileC(source: hvSrc, output: hvBin)
        try codesign(hvBin, entitlements: signHypervisorWithEntitlement ? Self.hypervisorEntitlements : nil)

        let hostBin = hostMacOS.appendingPathComponent("vphone-host")
        try compileHostHelper(output: hostBin)
        try codesign(hostApp, entitlements: nil)

        return FakeBundleLayout(
            bundle: bundle,
            hvExecutable: hvBin,
            hostApp: hostApp,
            hostExecutable: hostBin,
        )
    }
}
