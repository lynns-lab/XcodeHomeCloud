package struct VMGuestInfo: Codable, Equatable, Sendable {
    package let macOS: String?
    package let xcode: String?
    package let preflight: CompilationCacheUsage

    package init(macOS: String?, xcode: String?, preflight: CompilationCacheUsage) {
        self.macOS = macOS
        self.xcode = xcode
        self.preflight = preflight
    }
    package static func directoryName(_ slot: Int) -> String {
        slot == 1 ? ".xhr-transient-vm" : ".xhr-transient-vm-\(slot)"
    }
}
