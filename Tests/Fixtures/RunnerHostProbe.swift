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
        RunnerHostApplication.main(authorization: { id, access in
            guard !FileManager.default.fileExists(atPath: home.appending(path: "disconnected").path) else {
                try Data().write(to: home.appending(path: "denied-\(id)"))
                throw CocoaError(.userCancelled)
            }
            return access == .connect ? .init(repository: "fixture/Project", registrationToken: String(id)) : nil
        }, transport: { try await actions.send($0) })
    }
}

private actor Actions {
    let home: URL
    private var delivered: Set<Int> = []
    private var started: Set<Int> = []
    private var emptyMessages: Set<Int> = []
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
            let roots = home.appending(path: "Library/XcodeRunnerKit/runners")
            let folder = try FileManager.default.contentsOfDirectory(at: roots, includingPropertiesForKeys: nil).first { folder in
                guard let data = try? Data(contentsOf: folder.appending(path: ".runner")),
                      let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
                return settings["agentId"] as? Int == id
            }
            switch (request.httpMethod, parts.last) {
            case ("GET", "runnerscalesets"): response = ["value": []]
            case ("GET", _) where parts.dropLast().last == "runnerscalesets":
                if let folder, FileManager.default.fileExists(atPath: folder.appending(path: "sent-stale-demand").path) {
                    let failed = folder.appending(path: "statistics-unavailable")
                    if !FileManager.default.fileExists(atPath: failed.path) {
                        try Data().write(to: failed)
                        return (Data(), HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil)!)
                    }
                    try Data().write(to: folder.appending(path: "verified-demand"))
                }
                let withdrawn = folder.map { FileManager.default.fileExists(atPath: $0.appending(path: "withdrawn").path) } ?? false
                response = ["statistics": ["totalAssignedJobs": withdrawn ? 0 : 1, "totalAvailableJobs": withdrawn ? 1 : 0]]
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
                emptyMessages.remove(id)
                var available = 0
                if let folder {
                    try Data().write(to: folder.appending(path: "subscribed"))
                    if FileManager.default.fileExists(atPath: folder.appending(path: "recover-offer").path),
                       FileManager.default.fileExists(atPath: folder.appending(path: "acknowledged").path),
                       !FileManager.default.fileExists(atPath: folder.appending(path: "acquired").path) {
                        delivered.insert(id)
                        available = 1
                    }
                }
                response = ["sessionId": UUID().uuidString, "messageQueueUrl": "https://fixture.invalid/\(id)/messages",
                            "messageQueueAccessToken": "queue", "statistics": ["totalAssignedJobs": 0, "totalAvailableJobs": available]]
            case ("GET", "acquirablejobs"):
                if delivered.contains(id), let folder, !FileManager.default.fileExists(atPath: folder.appending(path: "acknowledged").path) {
                    return (Data(), HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil)!)
                }
                if let folder { try Data().write(to: folder.appending(path: "recovered-offer")) }
                response = ["value": [["runnerRequestId": id + 1, "queueTime": "2026-01-01T12:01:00Z"],
                                      ["runnerRequestId": id, "workflowRunId": 47,
                                       "jobId": "00000000-0000-0000-0000-000000000047",
                                       "requestLabels": ["fixture"], "queueTime": "2026-01-01T12:00:00.123Z"]]]
            case ("PATCH", _) where parts.contains("sessions"):
                response = ["sessionId": parts.last!, "messageQueueUrl": "https://fixture.invalid/\(id)/messages",
                            "messageQueueAccessToken": "renewed-queue", "statistics": ["totalAssignedJobs": 0]]
            case ("GET", "messages"):
                guard let folder else { throw CocoaError(.fileNoSuchFile) }
                if FileManager.default.fileExists(atPath: folder.appending(path: "expire-credentials").path),
                   request.value(forHTTPHeaderField: "Authorization") == "Bearer queue" {
                    return (Data(), HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!)
                }
                let interrupted = folder.appending(path: "interrupted-poll")
                let retry = folder.appending(path: "retry-poll")
                if FileManager.default.fileExists(atPath: retry.path), FileManager.default.fileExists(atPath: folder.appending(path: "provisioned").path) {
                    try FileManager.default.moveItem(at: retry, to: interrupted)
                    return (Data(), HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil)!)
                }
                if FileManager.default.fileExists(atPath: interrupted.path) {
                    try FileManager.default.moveItem(at: interrupted, to: folder.appending(path: "poll-recovered"))
                }
                if delivered.contains(id), let capacity = request.value(forHTTPHeaderField: "X-ScaleSetMaxCapacity") {
                    try Data(capacity.utf8).write(to: folder.appending(path: "capacity-after-offer"), options: .atomic)
                }
                let stale = folder.appending(path: "stale-demand")
                if FileManager.default.fileExists(atPath: stale.path), FileManager.default.fileExists(atPath: folder.appending(path: "pid.json").path) {
                    try FileManager.default.removeItem(at: stale)
                    try FileManager.default.copyItem(at: folder.appending(path: "pid.json"), to: folder.appending(path: "sent-stale-demand"))
                    response = ["messageId": 3, "statistics": ["totalAssignedJobs": 0, "totalAvailableJobs": 1]]
                    break
                }
                if emptyMessages.insert(id).inserted {
                    response = ["messageId": 0]
                    break
                }
                if delivered.contains(id), FileManager.default.fileExists(atPath: folder.appending(path: "pid.json").path),
                   !FileManager.default.fileExists(atPath: folder.appending(path: "unused-worker").path),
                   !FileManager.default.fileExists(atPath: stale.path),
                   (!FileManager.default.fileExists(atPath: folder.appending(path: "sent-stale-demand").path) ||
                    FileManager.default.fileExists(atPath: folder.appending(path: "verified-demand").path)), started.insert(id).inserted {
                    let body = #"[{"messageType":"JobStarted","runnerRequestId":\#(id),"runnerAssignTime":"2026-01-01T12:02:00Z"}]"#
                    response = ["messageId": 2, "body": body]
                    break
                }
                let required = try? String(contentsOf: folder.appending(path: "required-label"), encoding: .utf8)
                if delivered.contains(id) || FileManager.default.fileExists(atPath: folder.appending(path: "no-work").path)
                    || required.map({ routingLabels[id]?.contains($0) != true }) == true {
                    try await Task.sleep(for: .milliseconds(100))
                    return (Data(), HTTPURLResponse(url: url, statusCode: 202, httpVersion: nil, headerFields: nil)!)
                }
                delivered.insert(id)
                let assigned = FileManager.default.fileExists(atPath: folder.appending(path: "assigned").path)
                let type = assigned ? "JobAssigned" : "JobAvailable"
                let request = assigned ? 0 : id
                let job = assigned ? "00000000-0000-0000-0000-000000000048" : "00000000-0000-0000-0000-000000000047"
                let completed = assigned ? #"{"messageType":"JobCompleted","runnerRequestId":0,"jobId":"00000000-0000-0000-0000-000000000049","finishTime":"2026-01-01T12:03:00Z"},"# : ""
                let body = #"[\#(completed){"messageType":"\#(type)","runnerRequestId":\#(request),"workflowRunId":47,"jobId":"\#(job)","requestLabels":["fixture"],"queueTime":"2026-01-01T12:00:00.123Z","scaleSetAssignTime":"2026-01-01T12:01:00Z","jobDisplayName":"fixture job details"}]"#
                response = ["messageId": 1, "body": body,
                            "statistics": ["totalAssignedJobs": assigned ? 1 : 0, "totalAvailableJobs": assigned ? 0 : 2]]
            case ("POST", "acquirejobs"):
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
            case ("DELETE", "3") where parts.contains("messages"):
                if let folder { try Data().write(to: folder.appending(path: "acknowledged-stale-demand")) }
                response = [:]
                status = 204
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
