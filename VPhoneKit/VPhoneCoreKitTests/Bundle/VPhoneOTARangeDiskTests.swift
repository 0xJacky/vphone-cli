import Darwin
import Foundation
import Testing
@testable import VPhoneCoreKit

struct VPhoneOTARangeDiskTests {
    private let marker = "VPHONE-OTA-RANGE-1\n1049088\nop01\nota-journal1\n"

    @Test func `only well-formed aligned OTA descriptors are accepted`() throws {
        let disk = try #require(VPhoneOTARangeDisk(marker))
        #expect(disk.size == 1049088)
        #expect(disk.operation == "op01")
        #expect(disk.snapshot == "ota-journal1")
        for (original, bad) in [
            ("1049088", "0"), ("1049088", "513"), ("1049088", "-512"),
            ("1049088", "1099511628288"), ("1049088", "9223372036854775808"),
            ("op01", ""), ("op01", "a/b"), ("op01", String(repeating: "z", count: 65)),
            ("ota-journal1", "ota-../escape"), ("ota-journal1", "other"),
        ] {
            #expect(VPhoneOTARangeDisk(marker.replacingOccurrences(of: original, with: bad)) == nil)
        }
        #expect(VPhoneOTARangeDisk(marker + "http://localhost/") == nil)
    }

    @Test func `the external checkpoint must match the exact operation and phase`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bundle = try VPhoneBundleOperations.create(
            .init(name: "test", cpuCount: 2, memoryMB: 4096, diskSizeGB: 1),
            in: VPhoneLibrary(root: root), resources: .romFixture(in: root))
        let dir = try VPhoneConfinedDirectory(root: bundle.url.path)
        #expect(try VPhoneOTARangeDisk.staged(in: dir, disk: dir.openRegularFile("Disk.img"), phase: .prepared) == nil)
        try Data(marker.utf8).write(to: bundle.url.appendingPathComponent("Disk.img"))
        let file = try dir.openRegularFile("Disk.img")
        var record = VPhoneOTAUpdate.Record(bundle: bundle, build: "24C101", version: "27.3.1", source: Data())
        record.operationID = "op01"
        record.snapshot = "ota-journal1"
        record.phase = .preparing
        record.externalSnapshot = true
        record.networkIsolated = true
        try VPhoneOTAUpdate.withLock(of: bundle) {
            try VPhoneOTAUpdate.write(record, of: bundle)
            #expect(try VPhoneOTARangeDisk.staged(in: dir, disk: file, phase: .preparing)?.snapshot == record.snapshot)
            for field in ["phase", "snapshot", "operation", "local", "online"] {
                var mismatch = record
                switch field {
                case "phase": mismatch.phase = .prepared
                case "snapshot": mismatch.snapshot = "ota-other"
                case "operation": mismatch.operationID = "other"
                case "local": mismatch.externalSnapshot = false
                default: mismatch.networkIsolated = false
                }
                try VPhoneOTAUpdate.write(mismatch, of: bundle)
                #expect(throws: VPhoneOTAUpdate.Failure.self) {
                    try VPhoneOTARangeDisk.staged(in: dir, disk: file, phase: .preparing)
                }
            }
        }
    }

    @Test func `one bounded HTTP byte range including a suffix or a clipped tail`() {
        func range(_ s: String) -> Range<Int>? { VPhoneOTARangeServer.interval(s, size: 512) }
        #expect(range("bytes=0-0") == 0..<1)
        #expect(range("bytes=1-511") == 1..<512)
        #expect(range("bytes=510-") == 510..<512)
        #expect(range("bytes=-1") == 511..<512)
        #expect(range("bytes=-1024") == 0..<512)
        #expect(range("bytes=510-\(Int.max)") == 510..<512)
        for invalid in ["bytes=1", "bytes=-", "bytes=-0", "bytes=512-", "bytes=1-0", "bytes=1-2,3-4",
                        "bytes=+1-2", "bytes=0-+2", "bytes=-+1", "bytes=0-\(Int.max)0", "other=1-2"] {
            #expect(range(invalid) == nil)
        }
    }

    private func fixture() throws -> (URL, VPhoneConfinedDirectory, VPhoneOTARangeDisk) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("OTARequests"), withIntermediateDirectories: true)
        let disk = try #require(VPhoneOTARangeDisk(marker))
        var data = Data(repeating: 0x42, count: disk.size)
        data[disk.size - 1] = 0x39
        try data.write(to: root.appendingPathComponent("OTABase.img"))
        try Data([1, 1, 1]).write(to: root.appendingPathComponent("OTAReady"))
        return (root, try VPhoneConfinedDirectory(root: root.path), disk)
    }

    private func read(_ server: VPhoneOTARangeServer, range: String) async throws -> Data {
        var request = URLRequest(url: server.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        request.setValue(range, forHTTPHeaderField: "Range")
        let (bytes, reply) = try await URLSession.shared.data(for: request)
        #expect((reply as? HTTPURLResponse)?.statusCode == 206)
        return bytes
    }

    @Test func `range sources must be owned single-link files of the expected size`() throws {
        let (root, dir, disk) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let base = root.appendingPathComponent("OTABase.img")
        let alias = root.appendingPathComponent("other")
        #expect(throws: VPhoneConfinedDirectoryError.self) {
            try VPhoneOTARangeServer(disk, directory: dir, owner: getuid() &+ 1)
        }
        try FileManager.default.linkItem(at: base, to: alias)
        #expect(throws: VPhoneConfinedDirectoryError.self) {
            try VPhoneOTARangeServer(disk, directory: dir, owner: getuid())
        }
        try FileManager.default.removeItem(at: alias)
        let ready = root.appendingPathComponent("OTAReady")
        try Data([1, 1]).write(to: ready)
        #expect(throws: VPhoneOTAUpdate.Failure.self) {
            try VPhoneOTARangeServer(disk, directory: dir, owner: getuid())
        }
        try FileManager.default.removeItem(at: ready)
        try FileManager.default.createSymbolicLink(at: ready, withDestinationURL: base)
        #expect(throws: VPhoneConfinedDirectoryError.self) {
            try VPhoneOTARangeServer(disk, directory: dir, owner: getuid())
        }
    }

    private func connectToServer(_ server: VPhoneOTARangeServer) throws -> FileHandle {
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = UInt16(try #require(server.url.port)).bigEndian
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EMFILE) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var one: Int32 = 1
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let length = socklen_t(address.sin_len)
        let result = withUnsafePointer(to: &address) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, length) }
        }
        guard result == 0 else { throw POSIXError(.ECONNREFUSED) }
        return handle
    }

    @Test func `a burst of range clients queues instead of resetting connections`() throws {
        let (root, dir, disk) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try VPhoneOTARangeServer(disk, directory: dir, owner: getuid())
        defer { server.stop() }
        // Hold every socket open before sending any request. Exceed the
        // worker limit to exercise listener suspension and resumption too.
        let sockets = try (0 ..< 72).map { _ in try connectToServer(server) }
        let request = "GET \(server.url.path) HTTP/1.1\r\nRange: bytes=0-0\r\nConnection: close\r\n\r\n"
        for socket in sockets {
            try socket.write(contentsOf: Data(request.utf8))
        }
        for socket in sockets {
            let reply = try #require(try socket.readToEnd())
            #expect(reply.starts(with: "HTTP/1.1 206".utf8))
            #expect(reply.last == 0x42)
        }
        try server.finish(in: dir)
    }

    @Test func `pipelined requests retain their own headers and response boundaries`() throws {
        let (root, dir, disk) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try VPhoneOTARangeServer(disk, directory: dir, owner: getuid())
        defer { server.stop() }
        let client = try connectToServer(server)
        let get = "GET \(server.url.path) HTTP/1.1\r\nRange: bytes="
        let requests = get + "0-0\r\n\r\n" + get + "-1\r\nConnection: close\r\n\r\n"
        try client.write(contentsOf: Data(requests.utf8))
        let reply = String(decoding: try #require(try client.readToEnd()), as: UTF8.self)
        #expect(reply.components(separatedBy: "HTTP/1.1 206").count == 3)
        #expect(reply.contains("Content-Range: bytes 0-0/1049088"))
        #expect(reply.contains("\r\n\r\nBHTTP/1.1 206"))
        #expect(reply.contains("Content-Range: bytes 1049087-1049087/1049088"))
        #expect(reply.hasSuffix("\r\n\r\n9"))
        try server.finish(in: dir)
    }

    @Test func `an unavailable block is requested and served only after publication`() async throws {
        let (root, dir, disk) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let ready = root.appendingPathComponent("OTAReady")
        let block = VPhoneOTARangeServer.block
        try Data([1, 0, 0]).write(to: ready)
        let server = try VPhoneOTARangeServer(disk, directory: dir, owner: getuid())
        defer { server.stop() }
        let task = Task { try await read(server, range: "bytes=\(block-1)-\(block+1)") }
        let hint = root.appendingPathComponent("OTARequests/1")
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: hint.path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let requested = FileManager.default.fileExists(atPath: hint.path)
        let data = try FileHandle(forWritingTo: root.appendingPathComponent("OTABase.img"))
        try data.seek(toOffset: UInt64(block))
        try data.write(contentsOf: Data([1, 2]))
        try data.close()
        let flags = try FileHandle(forWritingTo: ready)
        try flags.write(contentsOf: Data([1, 1, 1]))
        try flags.close()
        #expect(requested)
        #expect(try await task.value == Data([0x42, 1, 2]))
        #expect(try await read(server, range: "bytes=-1") == Data([0x39]))
        try server.finish(in: dir)
    }

    @Test func `a failed pull, incomplete map, changed read or replacement invalidates the shadow`() async throws {
        for fault in ["failed", "missing", "modified", "replaced"] {
            let (root, dir, disk) = try fixture()
            defer { try? FileManager.default.removeItem(at: root) }
            let ready = root.appendingPathComponent("OTAReady")
            let base = root.appendingPathComponent("OTABase.img")
            if fault == "failed" { try Data([1, 1, 255]).write(to: ready) }
            if fault == "missing" { try Data([1, 0, 1]).write(to: ready) }
            let server = try VPhoneOTARangeServer(disk, directory: dir, owner: getuid())
            defer { server.stop() }
            #expect(try await read(server, range: "bytes=0-0") == Data([0x42]))
            if fault == "modified" {
                let data = try FileHandle(forWritingTo: base)
                try data.write(contentsOf: Data([3]))
                try data.close()
            }
            if fault == "replaced" { try Data(contentsOf: base).write(to: base, options: .atomic) }
            #expect(throws: VPhoneOTAUpdate.Failure.self) { try server.finish(in: dir) }
        }
    }
}
