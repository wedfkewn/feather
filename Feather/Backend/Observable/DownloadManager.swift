//
//  enum.swift
//  Feather
//
//  Created by samara on 3.05.2025.
//

import Foundation
import Combine
import UIKit
import BackgroundTasks

class Download: Identifiable, @unchecked Sendable {
	@Published var progress: Double = 0.0
	@Published var bytesDownloaded: Int64 = 0
	@Published var totalBytes: Int64 = 0
	@Published var unpackageProgress: Double = 0.0
	
	var overallProgress: Double {
		onlyArchiving
		? unpackageProgress
		: (0.3 * unpackageProgress) + (0.7 * progress)
	}
	
	var task: URLSessionDownloadTask?
	var resumeData: Data?
	fileprivate var engine: RangeTransfer?
	fileprivate var worker: Task<Void, Never>?
	fileprivate var request: URLRequest?
	fileprivate var paused = false
	fileprivate var importing = false
	fileprivate var sampleTime = ProcessInfo.processInfo.systemUptime
	fileprivate var sampleBytes: Int64 = 0
	@Published var bytesPerSecond: Double = 0
	
	let id: String
	let url: URL
	let fileName: String
	let onlyArchiving: Bool
	var sourceProvenance: SourceAppProvenance?
	
	init(
		id: String,
		url: URL,
		onlyArchiving: Bool = false,
		sourceProvenance: SourceAppProvenance? = nil
	) {
		self.id = id
		self.url = url
		self.onlyArchiving = onlyArchiving
		self.sourceProvenance = sourceProvenance
		self.fileName = url.lastPathComponent
	}
}

class DownloadManager: NSObject, ObservableObject {
	static let shared = DownloadManager()
	
	@Published var downloads: [Download] = []
	
	var manualDownloads: [Download] {
		downloads.filter { isManualDownload($0.id) }
	}
	
	private var _session: URLSession!
	
	#if !targetEnvironment(macCatalyst)
	private func _updateBackgroundAudioState() {
		if #unavailable(iOS 26.0){
			if !downloads.isEmpty {
				BackgroundAudioManager.shared.start()
			} else  {
				BackgroundAudioManager.shared.stop()
			}
		}
	}
	#endif
	
	override init() {
		super.init()
		let configuration = URLSessionConfiguration.default
		_session = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
		NotificationCenter.default.addObserver(self, selector: #selector(enteredBackground),
			name: UIApplication.didEnterBackgroundNotification, object: nil)
	}
	
	func startDownload(
		from url: URL,
		id: String = UUID().uuidString,
		sourceProvenance: SourceAppProvenance? = nil
	) -> Download {
		return startDownload(from: url, headers: [:], id: id, sourceProvenance: sourceProvenance)
	}

	func startDownload(from url: URL, headers: [String: String], id: String = UUID().uuidString,
					   sourceProvenance: SourceAppProvenance? = nil) -> Download {
		var sourceRequest = URLRequest(url: url)
		sourceRequest.allHTTPHeaderFields = headers
		let request = DownloadRequests.clean(sourceRequest)
		let requestHasSourceProvenance = sourceProvenance != nil
		if let existingDownload = downloads.first(where: {
			$0.url == url && $0.request?.allHTTPHeaderFields == request.allHTTPHeaderFields
				&& ($0.sourceProvenance != nil) == requestHasSourceProvenance
		}) {
			resumeDownload(existingDownload)
			return existingDownload
		}
		
		let download = Download(id: id, url: url, sourceProvenance: sourceProvenance)
		
		download.request = request
		downloads.append(download)
		if UIApplication.shared.applicationState == .background || !["http", "https"].contains(url.scheme?.lowercased() ?? "") {
			startSingle(download)
		} else {
			startRanges(download)
		}

		#if !targetEnvironment(macCatalyst)
		if #available(iOS 26.0, *) {
			BackgroundTaskManager.shared.startTask(for: id, filename: url.lastPathComponent)
		} else {
			_updateBackgroundAudioState()
		}
		#endif
		
		return download
	}
	
	func startArchive(
		from url: URL,
		id: String = UUID().uuidString
	) -> Download {
		let download = Download(id: id, url: url, onlyArchiving: true)
		downloads.append(download)
		
		#if !targetEnvironment(macCatalyst)
		_updateBackgroundAudioState()
		#endif
		
		return download
	}
	
	private func directory() throws -> URL {
		let folder = FileManager.default.temporaryDirectory
			.appendingPathComponent("FeatherDownloads", isDirectory: true)
			.appendingPathComponent(UUID().uuidString, isDirectory: true)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
		return folder
	}

	private func startRanges(_ download: Download) {
		guard let request = download.request else { return }
		let engine = RangeTransfer()
		download.engine = engine
		let configured = UserDefaults.standard.integer(forKey: "Feather.downloadSegments")
		download.worker = Task { @MainActor in
			var staging: URL?
			defer { if let staging { try? FileManager.default.removeItem(at: staging) } }
			do {
				try Task.checkCancellation()
				let folder = try directory()
				staging = folder
				let file = try await engine.run(request, directory: folder, count: configured == 0 ? 8 : configured) { bytes, total in
					DispatchQueue.main.async {
						guard download.engine === engine, bytes >= download.bytesDownloaded else { return }
						self.update(download, bytes: bytes, total: total)
					}
				}
				guard download.engine === engine else { return }
				download.engine = nil
				download.worker = nil
				let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
				update(download, bytes: Int64(size), total: Int64(size))
				try handlePachageFile(url: file, dl: download) { try? FileManager.default.removeItem(at: folder) }
				staging = nil
			} catch {
				guard download.engine === engine else { return }
				startSingle(download)
			}
		}
	}

	private func startSingle(_ download: Download) {
		download.engine = nil
		download.worker?.cancel()
		download.worker = nil
		guard let request = download.request else { return }
		let task = _session.downloadTask(with: request)
		download.task = task
		update(download, bytes: 0, total: 0)
		if !download.paused { task.resume() }
	}

	@objc private func enteredBackground() {
		for download in downloads where download.engine != nil { startSingle(download) }
	}

	func pauseDownload(_ download: Download) {
		guard !download.paused, !download.importing else { return }
		download.paused = true
		download.task?.suspend()
		if let engine = download.engine { engine.pause(true) }
	}

	func resumeDownload(_ download: Download) {
		guard !download.importing else { return }
		if let data = download.resumeData {
			download.resumeData = nil
			download.task = _session.downloadTask(withResumeData: data)
			download.paused = true
		}
		guard download.paused else { return }
		download.paused = false
		download.task?.resume()
		if let engine = download.engine { engine.pause(false) }
	}

	func cancelDownload(_ download: Download) {
		if !Thread.isMainThread {
			DispatchQueue.main.async { self.cancelDownload(download) }
			return
		}
		download.engine = nil
		download.worker?.cancel()
		download.worker = nil
		download.task?.cancel()
		download.task = nil

		if let index = downloads.firstIndex(where: { $0 === download }) {
			downloads.remove(at: index)
			
			#if !targetEnvironment(macCatalyst)
			_updateBackgroundAudioState()

			if #available(iOS 26.0, *) {
				BackgroundTaskManager.shared.stopTask(for: download.id, success: false)
			}
			#endif
		}
	}
	
	func isManualDownload(_ string: String) -> Bool {
		return string.contains("FeatherManualDownload")
	}
	
	func getDownload(by id: String) -> Download? {
		return downloads.first(where: { $0.id == id })
	}
	
	func getDownloadIndex(by id: String) -> Int? {
		return downloads.firstIndex(where: { $0.id == id })
	}
	
	func getDownloadTask(by task: URLSessionDownloadTask) -> Download? {
		return downloads.first(where: { $0.task == task })
	}
}

extension DownloadManager: URLSessionDownloadDelegate {
	
	func handlePachageFile(url: URL, dl: Download, cleanup: @escaping () -> Void = {}) throws {
		guard !dl.importing else { return }
		dl.importing = true
		FR.handlePackageFile(url, download: dl) { error in
			cleanup()
			self.finish(dl, error: error)
		}
	}

	private func finish(_ download: Download, error: Error?) {
		guard let index = downloads.firstIndex(where: { $0 === download }) else { return }
		downloads.remove(at: index)
		if let error {
			UINotificationFeedbackGenerator().notificationOccurred(.error)
			UIAlertController.showAlertWithOk(title: .localized("Error"), message: error.localizedDescription)
		}
		#if !targetEnvironment(macCatalyst)
		if #available(iOS 26.0, *) { BackgroundTaskManager.shared.stopTask(for: download.id, success: error == nil) }
		_updateBackgroundAudioState()
		#endif
	}

	func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
					newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
		completionHandler(DownloadRequests.redirected(task, response: response, proposed: request))
	}

	func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
		guard let download = getDownloadTask(by: downloadTask) else { return }
		var staging: URL?
		do {
			if let http = downloadTask.response as? HTTPURLResponse,
			   http.statusCode != 200 || http.value(forHTTPHeaderField: "Content-Range") != nil {
				throw URLError(.badServerResponse)
			}
			let folder = try directory()
			staging = folder
			let name = downloadTask.response?.suggestedFilename ?? download.fileName
			let file = folder.appendingPathComponent(name.lowercased().hasSuffix(".tipa") ? "package.tipa" : "package.ipa")
			try FileManager.default.moveItem(at: location, to: file)
			try handlePachageFile(url: file, dl: download) { try? FileManager.default.removeItem(at: folder) }
		} catch {
			if let staging { try? FileManager.default.removeItem(at: staging) }
			finish(download, error: error)
		}
	}

	private func update(_ download: Download, bytes: Int64, total: Int64) {
		let now = ProcessInfo.processInfo.systemUptime
		let elapsed = now - download.sampleTime
		if bytes < download.sampleBytes || bytes == 0 {
			download.bytesPerSecond = 0
			download.sampleTime = now
			download.sampleBytes = bytes
		} else if elapsed >= 0.5 {
			download.bytesPerSecond = Double(bytes - download.sampleBytes) / elapsed
			download.sampleTime = now
			download.sampleBytes = bytes
		}
		download.progress = total > 0 ? Double(bytes) / Double(total) : 0
		download.bytesDownloaded = bytes
		download.totalBytes = total
		#if !targetEnvironment(macCatalyst)
		if #available(iOS 26.0, *) { BackgroundTaskManager.shared.updateProgress(for: download.id, progress: download.overallProgress) }
		#endif
	}

	func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
					totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
		guard let download = getDownloadTask(by: downloadTask) else { return }
		update(download, bytes: totalBytesWritten, total: totalBytesExpectedToWrite)
	}

	func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
		guard let error, let task = task as? URLSessionDownloadTask,
			  let download = getDownloadTask(by: task), !download.importing else { return }
		finish(download, error: error)
	}
}
