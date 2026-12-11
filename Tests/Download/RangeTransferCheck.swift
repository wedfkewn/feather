// Compile together with RangeTransfer.swift on macOS 13+ and run with fixture.py.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

@main
struct RangeTransferCheck {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = URL(string: "http://127.0.0.1:8765")!
        let (reference, _) = try await URLSession.shared.data(from: host.appendingPathComponent("good"))
        for path in ["good", "302", "307", "cross", "headers", "modified", "transient", "retry", "slow", "midpause", "ignore", "wrong", "changed", "unknown", "novalidator", "cancel"] {
            let directory = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let engine = RangeTransfer()
            var request = URLRequest(url: host.appendingPathComponent(["cancel", "midpause"].contains(path) ? "slow" : path))
            request.setValue("FeatherFixture", forHTTPHeaderField: "User-Agent")
            request.setValue("test", forHTTPHeaderField: "Authorization")
            request.setValue("private=test", forHTTPHeaderField: "Cookie")
            request.setValue("private", forHTTPHeaderField: "X-Private")
            request.setValue("https://test.invalid", forHTTPHeaderField: "Referer")
            request.setValue("bytes=invalid", forHTTPHeaderField: "Range")
            request.setValue("invalid", forHTTPHeaderField: "If-Range")
            engine.pause(path == "slow")
            let frozen = request
            let firstBlock = DispatchSemaphore(value: 0)
            let task = Task {
                try await engine.run(frozen, directory: directory, count: path == "midpause" ? 1 : 8) { bytes, _ in
                    if path == "midpause" && bytes == 512 * 1024 {
                        engine.pause(true)
                        firstBlock.signal()
                    }
                }
            }
            if path == "midpause" {
                let ready = await Task.detached { firstBlock.wait(timeout: .now() + 10) == .success }.value
                precondition(ready)
                try await Task.sleep(nanoseconds: 200_000_000)
                let file = directory.appendingPathComponent("transfer.part")
                let snapshot = try Data(contentsOf: file)
                precondition(snapshot.prefix(512 * 1024) == reference.prefix(512 * 1024))
                precondition(snapshot.dropFirst(512 * 1024).allSatisfy { $0 == 0 })
                engine.pause(false)
            }
            if path == "slow" {
                try await Task.sleep(nanoseconds: 100_000_000)
                precondition(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("transfer.part").path))
                engine.pause(false)
            }
            if path == "cancel" {
                try await Task.sleep(nanoseconds: 50_000_000)
                task.cancel()
            }
            let rejected = ["ignore", "wrong", "changed", "unknown", "novalidator", "cancel"].contains(path)
            do {
                let file = try await task.value
                let result = try Data(contentsOf: file)
                precondition(!rejected && reference == result, path)
            } catch {
                guard rejected else { throw error }
                let contents = try FileManager.default.contentsOfDirectory(atPath: directory.path)
                precondition(contents.isEmpty, path)
            }
            print("PASS", path)
        }
    }
}
