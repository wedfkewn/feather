//
//  Storage+Imported.swift
//  Feather
//
//  Created by samara on 11.04.2025.
//

import CoreData
import UIKit.UIImpactFeedbackGenerator

// MARK: - Class extension: Imported Apps
extension Storage {
	func addImported(
		uuid: String,
		source: URL? = nil,
		
		appName: String? = nil,
		appIdentifier: String? = nil,
		appVersion: String? = nil,
		appIcon: String? = nil,
		
		completion: @escaping (Error?) -> Void
	) {
		let context = self.context
		context.perform {
			let new = Imported(context: context)
			new.uuid = uuid
			new.source = source
			new.date = Date()
			new.identifier = appIdentifier
			new.name = appName
			new.icon = appIcon
			new.version = appVersion
			do {
				try context.save()
			} catch {
				context.delete(new)
				Task { @MainActor in completion(error) }
				return
			}
			Task { @MainActor in
				UIImpactFeedbackGenerator(style: .light).impactOccurred()
				completion(nil)
			}
		}
	}
}
