import Combine
import Foundation

@MainActor
final class ExternalIPAImports: ObservableObject {
	struct Notice: Identifiable, Equatable {
		let id = UUID()
		let name: String
		let message: String
		let succeeded: Bool
	}

	private struct InboxItem: Sendable {
		let origin: URL
		let directory: URL
		let package: URL
	}

	@Published private(set) var notices: [Notice] = []
	private var pending: [InboxItem] = []
	private var inFlight: Set<URL> = []
	private var importing = false

	func receive(_ source: URL) {
		guard source.isFileURL, inFlight.insert(source).inserted else { return }
		// Take the scope before leaving the onOpenURL callback. A plain local
		// URL can be readable even when there is no security scope to acquire.
		let acquiredScope = source.startAccessingSecurityScopedResource()
		Task {
			do {
				let item = try await Task.detached(priority: .userInitiated) {
					defer { if acquiredScope { source.stopAccessingSecurityScopedResource() } }
					return try Self.stage(source)
				}.value
				pending.append(item)
				beginNext()
			} catch {
				inFlight.remove(source)
				publish(name: source.lastPathComponent, error: error)
			}
		}
	}

	func dismiss(_ id: UUID) {
		notices.removeAll { $0.id == id }
	}

	private func beginNext() {
		guard !importing, !pending.isEmpty else { return }
		let item = pending.removeFirst()
		importing = true
		FR.handlePackageFile(item.package) { error in
			// FR calls back on the main actor after import has completed.
			Task { @MainActor in
				try? FileManager.default.removeItem(at: item.directory)
				self.inFlight.remove(item.origin)
				self.importing = false
				self.publish(name: item.origin.lastPathComponent, error: error)
				self.beginNext()
			}
		}
	}

	private func publish(name: String, error: Error?) {
		let notice = Notice(
			name: name,
			message: error?.localizedDescription ?? String(localized: "Added to your library."),
			succeeded: error == nil
		)
		notices.append(notice)
		if notices.count > 4 { notices.removeFirst() }
		// Leave failures visible until dismissed.
		if notice.succeeded {
			Task { [weak self] in
				try? await Task.sleep(nanoseconds: 8_000_000_000)
				self?.dismiss(notice.id)
			}
		}
	}

	private nonisolated static func stage(_ source: URL) throws -> InboxItem {
		let ext = source.pathExtension.lowercased()
		guard ["ipa", "tipa", "zip", ""].contains(ext), !source.hasDirectoryPath else {
			throw ExternalIPAArchive.ValidationError.notAPackage
		}
		let container = FileManager.default.temporaryDirectory
			.appendingPathComponent("FeatherShared-\(UUID().uuidString)", isDirectory: true)
		let isTIPA = ext == "tipa" || (ext == "zip" &&
			source.deletingPathExtension().pathExtension.lowercased() == "tipa")
		// Keep the payload name independent of arbitrary file-provider names.
		let target = container.appendingPathComponent(isTIPA ? "incoming.tipa" : "incoming.ipa")
		let fm = FileManager.default
		try fm.createDirectory(at: container, withIntermediateDirectories: false)
		do {
			let coordinator = NSFileCoordinator(filePresenter: nil)
			var coordinationError: NSError?
			var copyError: Error?
			coordinator.coordinate(readingItemAt: source, options: .withoutChanges, error: &coordinationError) { readable in
				do {
					let attrs = try readable.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
					guard attrs.isRegularFile == true, attrs.isSymbolicLink != true else {
						throw ExternalIPAArchive.ValidationError.notAPackage
					}
					try fm.copyItem(at: readable, to: target)
				} catch {
					copyError = error
				}
			}
			if let coordinationError { throw coordinationError }
			if let copyError { throw copyError }
			try ExternalIPAArchive.validate(target)
			return InboxItem(origin: source, directory: container, package: target)
		} catch {
			try? fm.removeItem(at: container)
			throw error
		}
	}
}
