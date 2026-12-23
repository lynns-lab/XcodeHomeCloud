import Foundation
import XcodeRunnerHostProtocol

/// The only copy at rest is on the coordinator. The paired Mac receives names and nonsecret values.
package struct RepositoryEnvironment: Sendable {
    private let store: any SecretStore

    package init(store: any SecretStore) { self.store = store }

    package func planningVariables() throws -> [String: String] {
        try executionValues().variables
    }

    package func executionValues() throws -> RepositoryValues {
        guard let data = try store.read() else { return RepositoryValues() }
        return try JSONDecoder().decode(RepositoryValues.self, from: data)
    }

    package func entries(of kind: RepositoryKeyKind, applying action: RepositoryEnvironmentRequest.Action,
                         to current: RepositoryValues) throws -> [RepositoryEntry] {
        var values = current
        let isSecret = kind == .secret
        let field = isSecret ? \RepositoryValues.secrets : \RepositoryValues.variables
        switch action {
        case .list: break
        case .set(let name, let value, let replacing):
            let key = try RepositoryEnvironmentRequest.executionName(name)
            guard !value.isEmpty, !value.utf8.contains(0) else {
                throw HostSettingsError("Enter a nonempty text value without NUL characters.")
            }
            guard (values[keyPath: field][key] != nil) == replacing else {
                throw HostSettingsError("This entry changed. Refresh the list before saving.")
            }
            guard (isSecret ? values.variables : values.secrets)[key] == nil else {
                throw HostSettingsError("Builds use one environment. Choose a name that is unique across secrets and variables.")
            }
            values[keyPath: field][key] = value
            try store.write(JSONEncoder().encode(values))
        case .remove(let name):
            values[keyPath: field].removeValue(forKey: name)
            if values.variables.isEmpty && values.secrets.isEmpty { try store.remove() }
            else { try store.write(JSONEncoder().encode(values)) }
        }
        return values[keyPath: field].keys.sorted().map {
            RepositoryEntry(name: $0, value: isSecret ? nil : values.variables[$0])
        }
    }
}

extension RepositoryEnvironmentRequest {
    package static func executionName(_ name: String) throws -> String {
        let key = try normalized(name)
        guard !["PATH", "HOME", "TMPDIR", "LANG", "DEVELOPER_DIR", "BASH_ENV", "ENV", "SHELL", "GIT_EXEC_PATH",
                "SWBBUILDSERVICE_PATH", "XCODE_XCCONFIG_FILE"].contains(key),
              !["DYLD_", "XCODE_RUNNER_", "TEST_RUNNER_"].contains(where: key.hasPrefix) else {
            throw HostSettingsError("The runner manages this name. Choose a different name.")
        }
        return key
    }
}
