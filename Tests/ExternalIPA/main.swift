import Foundation

var failures = 0
for arg in CommandLine.arguments.dropFirst() {
	let path = URL(fileURLWithPath: arg)
	let expected = path.lastPathComponent.hasPrefix("valid-")
	do {
		try ExternalIPAArchive.validate(path)
		print(expected ? "PASS \(path.lastPathComponent)" : "FAIL accepted \(path.lastPathComponent)")
		if !expected { failures += 1 }
	} catch {
		print(!expected ? "PASS rejected \(path.lastPathComponent)" : "FAIL \(path.lastPathComponent): \(error)")
		if expected { failures += 1 }
	}
}
if failures != 0 { exit(1) }
