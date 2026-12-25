import Foundation
import XcodeRunnerHostApp

/// A local Actions service for the separate-process service checks. Only the fixture executable links this transport.
@main
struct RunnerHostProbe {
    @MainActor static func main() {
        let arguments = CommandLine.arguments
        let home: URL
        if let index = arguments.firstIndex(of: "--home-directory"), arguments.indices.contains(index + 1) {
            home = URL(filePath: arguments[index + 1])
        } else {
            home = .homeDirectory
        }
        let actions = Actions(home: home)
        RunnerHostApplication.main(probe: (authorize: { id, issueToken in
            guard !FileManager.default.fileExists(atPath: home.appending(path: "disconnected").path) else {
                try Data().write(to: home.appending(path: "denied-\(id)"))
                throw CocoaError(.userCancelled)
            }
            return issueToken ? .init(repository: "fixture/Project", registrationToken: String(id)) : nil
        }, transport: { try await actions.send($0) }, waitForRetry: { id in
            let denied = home.appending(path: "denied-\(id)")
            guard FileManager.default.fileExists(atPath: denied.path) else {
                try await Task.sleep(for: .seconds(60))
                return
            }
            try await waitForReconnect(home.appending(path: "disconnected"))
            try FileManager.default.removeItem(at: denied)
        }))
    }

    /// The fixture removes this marker once it has checked that the disconnected runner was refused.
    private static func waitForReconnect(_ marker: URL) async throws {
        let file = open(marker.path, O_EVTONLY | O_CLOEXEC)
        guard file >= 0 else {
            if errno == ENOENT { return }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        let (events, done) = AsyncStream<Void>.makeStream()
        let changes = DispatchSource.makeFileSystemObjectSource(fileDescriptor: file, eventMask: .delete, queue: .global())
        changes.setEventHandler { done.finish() }
        changes.setRegistrationHandler {
            if !FileManager.default.fileExists(atPath: marker.path) { done.finish() }
        }
        changes.setCancelHandler { close(file) }
        changes.activate()
        defer { changes.cancel() }
        for await _ in events {}
        try Task.checkCancellation()
    }
}

private actor Actions {
    let home: URL
    private var delivered: Set<Int> = []
    private var started: Set<Int> = []
    private var acquired: Set<Int> = []
    private var routingLabels: [Int: [String]] = [:]

    init(home: URL) { self.home = home }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        let parts = url.pathComponents
        let response: Any
        var status = 200
        if parts.last == "runner-registration" {
            let id = String((request.value(forHTTPHeaderField: "Authorization") ?? "").dropFirst("RemoteAuth ".count))
            response = ["url": "https://fixture.invalid/" + id, "token": "admin"]
        } else {
            guard parts.count >= 3, let id = Int(parts[1]) else { throw URLError(.badURL) }
            let roots = home.appending(path: "Library/XcodeRunnerKit.noindex/runners")
            let folder = try FileManager.default.contentsOfDirectory(at: roots, includingPropertiesForKeys: nil).first { folder in
                guard let data = try? Data(contentsOf: folder.appending(path: ".runner")),
                      let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
                return settings["agentId"] as? Int == id
            }
            switch (request.httpMethod, parts.last) {
            case ("GET", "runnerscalesets"): response = ["value": []]
            case ("GET", _) where parts.dropLast().last == "runnerscalesets":
                response = ["statistics": ["totalAssignedJobs": 0]]
            case ("POST", "runnerscalesets"):
                struct Definition: Decodable {
                    struct Label: Codable { let name: String; let type: String }
                    let labels: [Label]
                }
                let labels = try JSONDecoder().decode(Definition.self, from: request.httpBody ?? Data()).labels
                routingLabels[id] = labels.map(\.name)
                if let folder {
                    try JSONEncoder().encode(routingLabels[id]).write(to: folder.appending(path: "routing-labels"), options: .atomic)
                }
                response = ["id": id, "labels": labels.map { ["name": $0.name, "type": $0.type] }]
            case ("POST", "sessions"):
                delivered.remove(id)
                started.remove(id)
                acquired.remove(id)
                if let folder { try Data().write(to: folder.appending(path: "subscribed")) }
                response = ["sessionId": UUID().uuidString, "messageQueueUrl": "https://fixture.invalid/\(id)/messages",
                            "messageQueueAccessToken": "queue", "statistics": ["totalAssignedJobs": 0]]
            case ("PATCH", _) where parts.contains("sessions"):
                response = ["sessionId": parts.last!, "messageQueueUrl": "https://fixture.invalid/\(id)/messages",
                            "messageQueueAccessToken": "renewed-queue", "statistics": ["totalAssignedJobs": 0]]
            case ("GET", "messages"):
                guard let folder else { throw CocoaError(.fileNoSuchFile) }
                if FileManager.default.fileExists(atPath: folder.appending(path: "expire-credentials").path),
                   request.value(forHTTPHeaderField: "Authorization") == "Bearer queue" {
                    return (Data(), HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!)
                }
                let capacity = request.value(forHTTPHeaderField: "X-ScaleSetMaxCapacity")
                if delivered.contains(id), FileManager.default.fileExists(atPath: folder.appending(path: "withdrawn").path) {
                    delivered.remove(id)
                    let body = #"[{"messageType":"JobCompleted","runnerRequestId":0,"jobId":"00000000-0000-0000-0000-000000000048","finishTime":"2026-01-01T12:03:00Z"}]"#
                    response = ["messageId": 3, "body": body, "statistics": ["totalAssignedJobs": 0]]
                    break
                }
                if acquired.remove(id) != nil {
                    response = ["messageId": 4, "statistics": ["totalAssignedJobs": 1]]
                    break
                }
                if delivered.contains(id), FileManager.default.fileExists(atPath: folder.appending(path: "pid.json").path),
                   !FileManager.default.fileExists(atPath: folder.appending(path: "unused-worker").path), started.insert(id).inserted {
                    let body = #"[{"messageType":"JobStarted","runnerRequestId":\#(id),"runnerId":\#(id),"runnerAssignTime":"2026-01-01T12:02:00Z"}]"#
                    response = ["messageId": 2, "body": body, "statistics": ["totalAssignedJobs": 1]]
                    break
                }
                let required = try? String(contentsOf: folder.appending(path: "required-label"), encoding: .utf8)
                if capacity == "0" || delivered.contains(id) || FileManager.default.fileExists(atPath: folder.appending(path: "no-work").path)
                    || required.map({ routingLabels[id]?.contains($0) != true }) == true {
                    try await Task.sleep(for: .milliseconds(100))
                    return (Data(), HTTPURLResponse(url: url, statusCode: 202, httpVersion: nil, headerFields: nil)!)
                }
                delivered.insert(id)
                let assigned = !FileManager.default.fileExists(atPath: folder.appending(path: "offer").path)
                let type = assigned ? "JobAssigned" : "JobAvailable"
                let request = assigned ? 0 : id
                let job = assigned ? "00000000-0000-0000-0000-000000000048" : "00000000-0000-0000-0000-000000000047"
                let body = #"[{"messageType":"\#(type)","runnerRequestId":\#(request),"workflowRunId":47,"jobId":"\#(job)","requestLabels":["fixture"],"queueTime":"2026-01-01T12:00:00.123Z","scaleSetAssignTime":"2026-01-01T12:01:00Z","jobDisplayName":"fixture job details"}]"#
                response = ["messageId": 1, "body": body,
                            "statistics": ["totalAssignedJobs": assigned ? 1 : 0, "totalAvailableJobs": assigned ? 0 : 2]]
            case ("POST", "acquirejobs"):
                acquired.insert(id)
                if let folder { try Data().write(to: folder.appending(path: "acquired")) }
                response = ["value": [id]]
            case ("POST", "generatejitconfig"):
                guard let folder else { throw CocoaError(.fileNoSuchFile) }
                let expiry = folder.appending(path: "expire-credentials")
                if FileManager.default.fileExists(atPath: expiry.path) {
                    try FileManager.default.removeItem(at: expiry)
                    return (Data(), HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!)
                }
                try Data().write(to: folder.appending(path: "provisioned"))
                let retireXcode = folder.appending(path: "remove-xcode-at-jit")
                if FileManager.default.fileExists(atPath: retireXcode.path) {
                    let tool = try String(contentsOf: retireXcode, encoding: .utf8)
                    try FileManager.default.removeItem(atPath: tool)
                    try FileManager.default.removeItem(at: retireXcode)
                }
                response = ["encodedJITConfig": folder.path, "runner": ["id": id]]
            case ("DELETE", "1") where parts.contains("messages"):
                if let folder { try Data().write(to: folder.appending(path: "acknowledged")) }
                response = [:]
                status = 204
            case ("DELETE", _) where Array(parts.dropLast().suffix(5)) == ["_apis", "distributedtask", "pools", "0", "agents"]:
                if let folder { try Data().write(to: folder.appending(path: "removed-jit-runner")) }
                response = [:]
                status = 204
            case ("DELETE", _) where parts.contains("messages") || parts.contains("sessions"):
                response = [:]
                status = 204
            default: throw URLError(.unsupportedURL)
            }
        }
        let data = try JSONSerialization.data(withJSONObject: response)
        return (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}
