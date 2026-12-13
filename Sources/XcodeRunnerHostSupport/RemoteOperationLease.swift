import Foundation
import Subprocess

extension PlatformOptions {
    package mutating func inheritRemoteOperation(_ lease: Int32, slot: Int32? = nil) {
        preSpawnProcessConfigurator = { _, actions in
            for descriptor in [lease, slot].compactMap({ $0 }) {
                let code = posix_spawn_file_actions_addinherit_np(&actions, descriptor)
                guard code == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
            }
        }
    }
}
