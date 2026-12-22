import Foundation

/// A build or test in a Git checkout on the dashboard.
public struct CloudBuildRequest: Sendable {
    public enum Action: String, Sendable { case build, test }

    /// The project, workspace or Package.swift file.
    public var source: URL
    public var scheme: String
    public var action: Action
    public var destination: String
    public var configuration = ""
    public var testPlan = ""
    public var onlyTesting = ""

    public init(source: URL, scheme: String, action: Action = .build, destination: String = "platform=macOS") {
        self.source = source
        self.scheme = scheme
        self.action = action
        self.destination = destination
    }

    package func invocation() throws -> (directory: URL, command: [String]) {
        guard source.isFileURL else { throw RemoteOperationFailure("Choose a source file on this Mac.") }
        let selector: String
        switch source.pathExtension {
        case "xcworkspace": selector = "--workspace=" + source.lastPathComponent
        case "xcodeproj": selector = "--project=" + source.lastPathComponent
        default:
            guard source.lastPathComponent == "Package.swift" else {
                throw RemoteOperationFailure("Choose an Xcode project, workspace or Package.swift.")
            }
            selector = "--package=."
        }
        guard !scheme.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RemoteOperationFailure("Enter a shared scheme.")
        }
        var arguments = [action.rawValue, selector, "--scheme=" + scheme]
        if !destination.isEmpty { arguments.append("--destination=" + destination) }
        var xcode: [String] = []
        if !configuration.isEmpty { xcode += ["-configuration", configuration] }
        if action == .test {
            if !testPlan.isEmpty { xcode += ["-testPlan", testPlan] }
            if !onlyTesting.isEmpty { xcode.append("-only-testing:" + onlyTesting) }
        }
        if !xcode.isEmpty { arguments += ["--"] + xcode }
        return (source.deletingLastPathComponent(), arguments)
    }
}

/// Arguments understood by the signed dashboard, including the explicit opt-in to a repository environment.
package enum DashboardCommand {
    package static func run(_ command: [String], outputDirectory: URL, repositoryEnvironment: String?, includePaths: [String] = [], submissionID: UUID? = nil) -> [String] {
        var arguments = ["--run-on-host", "--output-directory", outputDirectory.path(percentEncoded: false)]
        if let submissionID { arguments.append("--submission-id=" + submissionID.uuidString) }
        if let repositoryEnvironment { arguments.append("--repository-environment=" + repositoryEnvironment) }
        arguments += includePaths.map { "--include-path=\($0)" }
        return arguments + ["--"] + command
    }
}
