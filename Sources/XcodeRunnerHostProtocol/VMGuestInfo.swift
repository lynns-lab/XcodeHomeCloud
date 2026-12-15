package struct VMGuestInfo: Codable, Equatable, Sendable {
    package let macOS: String?
    package let xcode: String?
    package let iOSRuntimes: [String]?
    package let preflight: CompilationCacheUsage

    package init(macOS: String?, xcode: String?, iOSRuntimes: [String]? = nil, preflight: CompilationCacheUsage) {
        self.macOS = macOS
        self.xcode = xcode
        self.iOSRuntimes = iOSRuntimes
        self.preflight = preflight
    }
    package static func directoryName(_ slot: Int) -> String {
        slot == 1 ? ".xhr-transient-vm" : ".xhr-transient-vm-\(slot)"
    }
}
