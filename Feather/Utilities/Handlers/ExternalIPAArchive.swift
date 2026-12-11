import Foundation

/// Bounded preflight for file-provider packages before the existing Zip extractor
/// processes them. A PK signature alone does not make an archive an IPA.
enum ExternalIPAArchive {
	enum ValidationError: LocalizedError {
		case notAPackage, damaged, unsafeEntry, unsupported, limitsExceeded
		var errorDescription: String? {
			switch self {
			case .notAPackage: return NSLocalizedString("This file is not an IPA or TIPA app package.", comment: "External IPA validation error")
			case .damaged: return NSLocalizedString("The app archive is incomplete or damaged.", comment: "External IPA validation error")
			case .unsafeEntry: return NSLocalizedString("The app archive contains an unsafe file path or type.", comment: "External IPA validation error")
			case .unsupported: return NSLocalizedString("The app archive uses an unsupported ZIP format.", comment: "External IPA validation error")
			case .limitsExceeded: return NSLocalizedString("The app archive exceeds the import size limits.", comment: "External IPA validation error")
			}
		}
	}

	static func validate(_ url: URL) throws {
		let file = try FileHandle(forReadingFrom: url)
		defer { try? file.close() }
		let size = try file.seekToEnd()
		guard size >= 22 else { throw ValidationError.damaged }
		guard try read(file, position: 0, count: 4).u32(0) == 0x04034b50 else {
			throw ValidationError.notAPackage
		}
		let tailSize = Int(min(size, 65_557))
		let tail = try read(file, position: size - UInt64(tailSize), count: tailSize)
		guard let footer = stride(from: tail.count - 22, through: 0, by: -1).first(where: {
			tail.u32($0) == 0x06054b50 && $0 + 22 + Int(tail.u16($0 + 20)) == tail.count
		}) else { throw ValidationError.damaged }

		let diskCount = tail.u16(footer + 8)
		let count = tail.u16(footer + 10)
		let directorySize = UInt64(tail.u32(footer + 12))
		let directoryStart = UInt64(tail.u32(footer + 16))
		let endOfDirectory = size - UInt64(tailSize) + UInt64(footer)
		guard tail.u16(footer + 4) == 0, tail.u16(footer + 6) == 0,
			  count == diskCount, count != UInt16.max, directorySize != UInt64(UInt32.max),
			  directoryStart != UInt64(UInt32.max) else { throw ValidationError.unsupported }
		guard count > 0, directoryStart + directorySize == endOfDirectory else {
			throw ValidationError.damaged
		}
		guard directorySize <= 32 * 1024 * 1024 else { throw ValidationError.limitsExceeded }
		let directory = try read(file, position: directoryStart, count: Int(directorySize))
		var position = 0
		var totalUnpacked: UInt64 = 0
		var seen = Set<String>()
		var packagePlist = false
		var localSpans: [Range<UInt64>] = []
		for _ in 0..<Int(count) {
			guard position + 46 <= directory.count, directory.u32(position) == 0x02014b50 else {
				throw ValidationError.damaged
			}
			let flags = directory.u16(position + 8)
			let method = directory.u16(position + 10)
			let checksum = directory.u32(position + 16)
			let packed = UInt64(directory.u32(position + 20))
			let unpacked = UInt64(directory.u32(position + 24))
			let nameSize = Int(directory.u16(position + 28))
			let extraSize = Int(directory.u16(position + 30))
			let commentSize = Int(directory.u16(position + 32))
			let mode = (directory.u32(position + 38) >> 16) & 0xF000
			let localOffset = UInt64(directory.u32(position + 42))
			let nameStart = position + 46
			let next = nameStart + nameSize + extraSize + commentSize
			guard nameSize > 0, next <= directory.count else { throw ValidationError.damaged }
			guard directory.u16(position + 34) == 0, flags & 0x2041 == 0,
				  method == 0 || method == 8,
				  packed != UInt64(UInt32.max), unpacked != UInt64(UInt32.max) else {
				throw ValidationError.unsupported
			}
			guard mode == 0 || mode == 0x4000 || mode == 0x8000 else {
				throw ValidationError.unsafeEntry
			}
			let nameBytes = directory.subdata(in: nameStart..<(nameStart + nameSize))
			guard let name = String(data: nameBytes, encoding: .utf8) else { throw ValidationError.unsupported }
			let isDirectory = name.hasSuffix("/")
			let path = isDirectory ? String(name.dropLast()) : name
			let parts = path.split(separator: "/", omittingEmptySubsequences: false)
			guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
				  !name.contains("\\"), !name.contains(":"), !name.contains("\0"),
				  seen.insert(path.precomposedStringWithCanonicalMapping.lowercased()).inserted else {
				throw ValidationError.unsafeEntry
			}

			guard localOffset + 30 <= directoryStart else { throw ValidationError.damaged }
			let header = try read(file, position: localOffset, count: 30)
			guard header.u32(0) == 0x04034b50, header.u16(6) == flags, header.u16(8) == method,
				  Int(header.u16(26)) == nameSize else { throw ValidationError.damaged }
			let payloadOffset = localOffset + 30 + UInt64(nameSize) + UInt64(header.u16(28))
			guard payloadOffset + packed <= directoryStart,
				  try read(file, position: localOffset + 30, count: nameSize) == nameBytes else {
				throw ValidationError.damaged
			}
			// If there is no data descriptor, local metadata must agree with
			// the central record the extractor sees.
			if flags & 8 == 0 {
				guard header.u32(14) == checksum, UInt64(header.u32(18)) == packed,
					  UInt64(header.u32(22)) == unpacked else { throw ValidationError.damaged }
			}
			if method == 0 && packed != unpacked { throw ValidationError.damaged }
			localSpans.append(localOffset..<(payloadOffset + packed))
			totalUnpacked += unpacked
			guard totalUnpacked <= 12 * 1024 * 1024 * 1024 else { throw ValidationError.limitsExceeded }
			if parts.count == 3, parts[0] == "Payload",
			   parts[1].lowercased().hasSuffix(".app"), parts[2] == "Info.plist",
			   !isDirectory, unpacked > 0 {
				packagePlist = true
			}
			position = next
		}
		guard position == directory.count else { throw ValidationError.damaged }
		let spans = localSpans.sorted { $0.lowerBound < $1.lowerBound }
		guard zip(spans, spans.dropFirst()).allSatisfy({ first, second in
			first.upperBound <= second.lowerBound
		}) else { throw ValidationError.damaged }
		guard packagePlist else { throw ValidationError.notAPackage }
		#if os(Linux)
		let capacity = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity.map(Int64.init)
		#else
		let capacity = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
			.volumeAvailableCapacityForImportantUsage
		#endif
		if let free = capacity, free > 0, totalUnpacked + size > UInt64(free) {
			throw ValidationError.limitsExceeded
		}
	}

	private static func read(_ file: FileHandle, position: UInt64, count: Int) throws -> Data {
		try file.seek(toOffset: position)
		guard let data = try file.read(upToCount: count), data.count == count else {
			throw ValidationError.damaged
		}
		return data
	}
}

private extension Data {
	func u16(_ offset: Int) -> UInt16 {
		UInt16(self[offset]) | UInt16(self[offset + 1]) << 8
	}
	func u32(_ offset: Int) -> UInt32 {
		UInt32(u16(offset)) | UInt32(u16(offset + 2)) << 16
	}
}
