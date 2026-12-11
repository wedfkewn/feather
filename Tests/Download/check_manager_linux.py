"""Exercise the manager on Linux with UIKit/background and final import replaced by test doubles.
Start fixture.py, then pass the Swift compiler path as the only argument.
"""
import pathlib
import re
import subprocess
import sys
import tempfile

root = pathlib.Path(__file__).resolve().parents[2]
source = root / "Feather/Backend/Observable"
manager = (source / "DownloadManager.swift").read_text()
manager = re.sub(r"import (Combine|UIKit|BackgroundTasks)\n", "", manager)
manager = re.sub(r"NotificationCenter.default.addObserver\(self, selector: #selector\(enteredBackground\),\s*name: UIApplication.didEnterBackgroundNotification, object: nil\)", "", manager)
manager = manager.replace("@objc private func enteredBackground()", "func enteredBackground()")
manager = manager.replace("if !Thread.isMainThread {", "if false {")  # Linux MainActor uses a dispatch worker.
manager = manager.replace("#if !targetEnvironment(macCatalyst)", "#if canImport(UIKit)")
doubles = """
import Foundation
import FoundationNetworking
protocol ObservableObject {}
@propertyWrapper struct Published<Value> { var wrappedValue: Value }
struct SourceAppProvenance {}
enum AppState { case active, background }
class UIApplication { static let shared = UIApplication(); var applicationState: AppState = .active }
class UINotificationFeedbackGenerator { enum Kind { case error }; func notificationOccurred(_ kind: Kind) {} }
class UIAlertController { static func showAlertWithOk(title: String, message: String) { print(message) } }
extension String { static func localized(_ text: String) -> String { text } }
enum FR {
    static var files = [Data]()
    static func handlePackageFile(_ url: URL, download: Download, completion: @escaping (Error?) -> Void) {
        do { files.append(try Data(contentsOf: url)); completion(nil) } catch { completion(error) }
    }
}
"""
harness = """
import Foundation
import FoundationNetworking
@main struct ManagerCheck {
    @MainActor static func main() async throws {
        let manager = DownloadManager.shared
        let base = URL(string: "http://127.0.0.1:8765")!
        let (ref, _) = try await URLSession.shared.data(from: base.appendingPathComponent("good"))
        for route in ["good", "ignore", "wrong", "changed", "handoff", "cancel"] {
            let url = base.appendingPathComponent(["handoff","cancel"].contains(route) ? "slow" : route)
            let download = manager.startDownload(from: url)
            precondition(manager.startDownload(from: url) === download)
            if route == "cancel" { manager.cancelDownload(download) }
            if route == "handoff" {
                manager.pauseDownload(download)
                manager.enteredBackground()
                try await Task.sleep(nanoseconds: 100_000_000)
                precondition(FR.files.isEmpty && download.task != nil)
                manager.resumeDownload(download)
            }
            for _ in 0..<300 {
                if manager.downloads.isEmpty { break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            try await Task.sleep(nanoseconds: 100_000_000)
            precondition(manager.downloads.isEmpty)
            precondition(FR.files == (route == "cancel" ? [] : [ref]), route)
            FR.files.removeAll()
            print("PASS manager", route)
        }
    }
}
"""
with tempfile.TemporaryDirectory() as temp:
    folder = pathlib.Path(temp)
    adapted = folder / "Manager.swift"
    adapted.write_text(doubles + manager)
    check = folder / "Check.swift"
    check.write_text(harness)
    exe = folder / "check"
    subprocess.run([sys.argv[1], "-swift-version", "5", "-module-cache-path", str(folder/"cache"),
                    "-use-ld=bfd", str(source/"RangeTransfer.swift"), str(adapted),
                    str(check), "-o", str(exe)], check=True)
    subprocess.run([str(exe)], check=True)
