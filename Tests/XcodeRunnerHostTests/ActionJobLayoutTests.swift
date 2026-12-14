import Foundation
import Testing
@testable import XcodeRunnerHostApp

struct ActionJobLayoutTests {
    private func job(_ id: Int64, _ name: String, conclusion: String? = nil) -> ActionJob {
        ActionJob(id: id, name: name, status: conclusion == nil ? "queued" : "completed",
                  conclusion: conclusion, htmlUrl: nil, steps: nil)
    }

    private func graph(_ jobs: ActionJobGraph.Job...) -> ActionJobGraph {
        ActionJobGraph(jobs: jobs, reason: nil)
    }

    @Test func keepsTheListUnlessTwoRunJobsAreConnected() {
        let build = ActionJobGraph.Job(id: "build", jobIDs: [1], needs: [])
        let jobs = [job(1, "Build"), job(2, "Test")]
        #expect(ActionJobLayout(graph: nil, jobs: jobs) == nil)
        #expect(ActionJobLayout(graph: .unavailable("No workflow."), jobs: jobs) == nil)
        #expect(ActionJobLayout(graph: graph(), jobs: []) == nil)
        #expect(ActionJobLayout(graph: graph(build), jobs: [jobs[0]]) == nil)
        let independent = graph(build, .init(id: "test", jobIDs: [2], needs: []))
        #expect(ActionJobLayout(graph: independent, jobs: jobs) == nil)
        for ids: [Int64]? in [nil, []] {
            let test = ActionJobGraph.Job(id: "test", jobIDs: ids, needs: ["build"])
            #expect(ActionJobLayout(graph: graph(build, test), jobs: jobs) == nil)
        }
    }

    @Test func missingLinkInAChainDoesNotCreateAShortcut() throws {
        let jobs = [job(1, "Build"), job(2, "Test"), job(3, "Report"), job(4, "Publish")]
        func chain(report: [Int64]) -> ActionJobGraph {
            graph(.init(id: "build", jobIDs: [1], needs: []),
                  .init(id: "test", jobIDs: [2], needs: ["build"]),
                  .init(id: "report", jobIDs: report, needs: ["test"]),
                  .init(id: "publish", jobIDs: [4], needs: ["report"]))
        }
        let full = try #require(ActionJobLayout(graph: chain(report: [3]), jobs: jobs))
        #expect(full.columns.map { $0.map(\.id) } == [[.job(1)], [.job(2)], [.job(3)], [.job(4)]])
        #expect(full.connected(to: .job(2)) == [.job(1), .job(2), .job(3)])
        let partial = try #require(ActionJobLayout(graph: chain(report: []), jobs: jobs.filter { $0.id != 3 }))
        #expect(partial.columns.map { $0.map(\.id) } == [[.job(1)], [.job(2)], [], [.job(4)]])
        #expect(partial.edges == [.init(from: .job(1), to: .job(2))])
    }

    @Test func followsForwardReferencesAndDrawsEveryDirectDependency() throws {
        let graph = graph(
            .init(id: "join", jobIDs: [4], needs: ["left", "right", "root"]),
            .init(id: "left", jobIDs: [3], needs: ["root"]),
            .init(id: "right", jobIDs: [2], needs: ["root"]),
            .init(id: "root", jobIDs: [1], needs: [])
        )
        let jobs = [job(1, "Build"), job(2, "Test"), job(3, "Lint"), job(4, "Package")]
        let layout = try #require(ActionJobLayout(graph: graph, jobs: jobs))
        #expect(layout.columns.map { $0.map(\.id) } == [[.job(1)], [.job(3), .job(2)], [.job(4)]])
        #expect(layout.edges == [.init(from: .job(3), to: .job(4)), .init(from: .job(2), to: .job(4)),
                                 .init(from: .job(1), to: .job(4)), .init(from: .job(1), to: .job(3)),
                                 .init(from: .job(1), to: .job(2))])
        #expect(layout.columns.last?.first?.needs == ["Lint", "Test", "Build"])
        #expect(layout.connected(to: .job(3)) == [.job(1), .job(3), .job(4)])
    }

    @Test func lateJobsFillTheirDefinedPositionsWithoutMovingSuccessorsToAnotherColumn() throws {
        func layout(late: [Int64], jobs: [ActionJob]) throws -> ActionJobLayout {
            let graph = graph(
                .init(id: "build", jobIDs: [1], needs: []),
                .init(id: "lint", jobIDs: late, needs: ["build"]),
                .init(id: "test", jobIDs: [3], needs: ["build"]),
                .init(id: "report", jobIDs: [4], needs: ["lint"])
            )
            return try #require(ActionJobLayout(graph: graph, jobs: jobs))
        }
        let jobs = [job(1, "Build"), job(3, "Test"), job(4, "Report")]
        let initial = try layout(late: [], jobs: jobs)
        #expect(initial.columns.map { $0.map(\.id) } == [[.job(1)], [.job(3)], [.job(4)]])
        #expect(initial.edges == [.init(from: .job(1), to: .job(3))])
        #expect(initial.columns.last?.first?.needs == ["lint"])
        let updated = try layout(late: [2], jobs: jobs + [job(2, "Lint")])
        #expect(updated.columns.map { $0.map(\.id) } == [[.job(1)], [.job(2), .job(3)], [.job(4)]])
        #expect(updated.edges.last == .init(from: .job(2), to: .job(4)))
    }

    @Test func groupsOnlyConfirmedJobsAndKeepsOrderAcrossRefreshes() throws {
        let definitions = try WorkflowJobDefinitions.read("""
            jobs:
              build:
                runs-on: macos
              test:
                needs: build
                strategy:
                  matrix:
                    os: [iOS, macOS]
              check:
                needs: build
              results:
                needs: test
              deploy:
                name: Deploy ${{ inputs.target }}
                needs: results
            """)
        let jobs = [job(1, "build"), job(2, "test (iOS)"), job(3, "test (macOS)"), job(4, "check"),
                    job(5, "results"), job(6, "test (tvOS)"), job(7, "Deploy Beta")]
        var failed = job(3, "test (macOS)", conclusion: "failure")
        failed.startedAt = Date(timeIntervalSince1970: 100)
        failed.completedAt = Date(timeIntervalSince1970: 180)
        let updated = jobs.reversed().map { item in
            switch item.id {
            case 2: job(2, item.name, conclusion: "success")
            case 3: failed
            default: item
            }
        }
        for (list, summary) in [(jobs, "2 queued"), (updated, "1 failed · 1 succeeded")] {
            let graph = ActionJobGraph.resolve(definitions: definitions, jobs: list)
            let layout = try #require(ActionJobLayout(graph: graph, jobs: list))
            #expect(layout.columns.map { $0.map(\.id) } == [[.job(1)], [.matrix("test"), .job(4)], [.job(5)]])
            #expect(layout.unmatched.map(\.id) == [6, 7])
            #expect(layout.edges == [.init(from: .job(1), to: .matrix("test")), .init(from: .job(1), to: .job(4)),
                                     .init(from: .matrix("test"), to: .job(5))])
            let matrix = layout.columns[1][0]
            #expect(matrix.jobs.map(\.id) == [2, 3])
            #expect(matrix.summary == summary)
            #expect(layout.columns.last?.first?.needs == ["test (iOS)", "test (macOS)"])
        }
    }

    @Test func matrixStatusShowsSuccessOnlyWhenAllJobsSucceedRegardlessOfOrder() {
        let success = job(1, "iOS", conclusion: "success")
        let cancelled = job(2, "macOS", conclusion: "cancelled")
        let running = ActionJob(id: 3, name: "tvOS", status: "in_progress", conclusion: nil, htmlUrl: nil, steps: nil)
        let queued = job(4, "watchOS")
        let skipped = job(5, "visionOS", conclusion: "skipped")

        func check(_ first: ActionJob, _ second: ActionJob, expecting state: HostRun.State) {
            for jobs in [[first, second], [second, first]] {
                let box = ActionJobLayout.Box(id: .matrix("test"), jobs: jobs, needs: [])
                #expect(box.statusJob?.state == state, "\(jobs.map { $0.conclusion ?? $0.status })")
            }
        }
        check(success, cancelled, expecting: .interrupted)
        check(success, skipped, expecting: .interrupted)
        check(cancelled, running, expecting: .interrupted)
        check(job(1, "iOS", conclusion: "stale"), running, expecting: .interrupted)
        check(job(1, "iOS", conclusion: "failure"), cancelled, expecting: .failed)
        check(running, queued, expecting: .running)
        check(queued, skipped, expecting: .queued)
        check(skipped, job(1, "iOS", conclusion: "unknown"), expecting: .interrupted)
        check(success, job(2, "macOS", conclusion: "success"), expecting: .succeeded)
    }

    @MainActor @Test func selectingAJobExpandsItsMatrixAndKeepsOpenGroupsUntilTheNextAttempt() async throws {
        let details = ActionDetails()
        let jobs = [job(1, "Build"), job(2, "iOS"), job(3, "macOS"), job(4, "Debug"), job(5, "Release")]
        let graph = graph(
            .init(id: "build", jobIDs: [1], needs: []),
            .init(id: "test", jobIDs: [2, 3], needs: ["build"]),
            .init(id: "package", jobIDs: [4, 5], needs: ["test"])
        )
        await details.watch(attempt: 1) { _ in .actionJobs(jobs, dependencies: graph) }
        #expect(details.expandedMatrices.isEmpty)
        let layout = try #require(ActionJobLayout(graph: details.dependencies, jobs: jobs))
        let matrix = try #require(layout.columns[1].first)
        details.activate(matrix.id)
        #expect(details.selectedJobID == 1)
        #expect(details.expandedMatrices == ["test"])
        details.activate(.job(matrix.jobs[0].id))
        #expect(details.selectedJob?.id == 2)
        #expect(details.expandedMatrices == ["test"])
        let entry = try #require(details.selectedDependencies?.neededBy.last)
        details.selectDependency(entry)
        #expect(details.selectedJobID == 5)
        #expect(details.expandedMatrices == ["test", "package"])
        let selection = details.graphSelection
        await details.watch(attempt: 1) { _ in .actionJobs(jobs.reversed(), dependencies: graph) }
        #expect(details.selectedJobID == 5)
        #expect(details.expandedMatrices == ["test", "package"])
        #expect(details.graphSelection == selection)
        details.activate(matrix.id)
        #expect(details.graphSelection == selection)
        await details.watch(attempt: 1) { _ in .actionJobs(jobs, dependencies: graph) }
        #expect(details.expandedMatrices == ["package"])
        await details.watch(attempt: 2) { _ in .actionJobs(jobs, dependencies: graph) }
        #expect(details.expandedMatrices.isEmpty)
    }

    @MainActor @Test func keepsTheSelectedMatrixCollapsedUntilTheJobIsSelectedAgain() async {
        let details = ActionDetails()
        let jobs = [job(1, "Build"), job(2, "iOS", conclusion: "failure"), job(3, "macOS")]
        let graph = graph(.init(id: "build", jobIDs: [1], needs: []),
                          .init(id: "test", jobIDs: [2, 3], needs: ["build"]))
        await details.watch { _ in .actionJobs(jobs, dependencies: graph) }
        #expect(details.expandedMatrices == ["test"])
        details.activate(.matrix("test"))
        #expect(details.selectedJobID == 2)
        #expect(details.expandedMatrices.isEmpty)

        await details.watch { _ in .actionJobs(jobs.reversed(), dependencies: graph) }
        #expect(details.selectedJobID == 2)
        #expect(details.expandedMatrices.isEmpty)
        details.activate(.job(2))
        #expect(details.expandedMatrices == ["test"])
    }

    @MainActor @Test func expandsWhenTheSelectedJobGainsAnotherMatrixMember() async {
        let details = ActionDetails()
        let jobs = [job(1, "Build"), job(3, "iOS", conclusion: "failure")]
        func refresh(_ list: [ActionJob]) async {
            let graph = graph(.init(id: "build", jobIDs: [1], needs: []),
                              .init(id: "test", jobIDs: list.dropFirst().map(\.id), needs: ["build"]))
            await details.watch { _ in .actionJobs(list, dependencies: graph) }
        }
        await refresh(jobs)
        let selection = details.graphSelection
        #expect(selection?.jobID == 3)
        await refresh(jobs + [job(2, "macOS")])
        #expect(details.selectedJobID == 3)
        #expect(details.graphSelection != selection)
        #expect(details.graphSelection?.jobID == 3)
        #expect(details.graphSelection?.matrixID == "test")
        #expect(details.expandedMatrices == ["test"])
    }

    @Test func arrowKeysUseVisibleRowsAndClosestDirectConnections() throws {
        let graph = graph(
            .init(id: "build", jobIDs: [1], needs: []),
            .init(id: "test", jobIDs: [2, 3], needs: ["build"]),
            .init(id: "lint", jobIDs: [4], needs: ["build"]),
            .init(id: "report", jobIDs: [5], needs: ["test", "lint", "build"])
        )
        let jobs = [job(1, "Build"), job(2, "iOS"), job(3, "macOS"), job(4, "Lint"), job(5, "Report")]
        let layout = try #require(ActionJobLayout(graph: graph, jobs: jobs))
        let matrix = ActionJobLayout.Target.matrix("test")
        let frames: [ActionJobLayout.Target: CGRect] = [
            .job(1): CGRect(x: 0, y: 0, width: 200, height: 50),
            matrix: CGRect(x: 240, y: 0, width: 200, height: 50),
            .job(2): CGRect(x: 240, y: 60, width: 200, height: 50),
            .job(3): CGRect(x: 240, y: 120, width: 200, height: 50),
            .job(4): CGRect(x: 240, y: 180, width: 200, height: 50),
            .job(5): CGRect(x: 480, y: 140, width: 200, height: 50)
        ]
        #expect(layout.neighbor(of: .job(1), in: .job(1), moving: .right, frames: frames) == matrix)
        #expect(layout.neighbor(of: matrix, in: matrix, moving: .down, frames: frames) == .job(2))
        #expect(layout.neighbor(of: .job(4), in: .job(4), moving: .up, frames: frames) == .job(3))
        #expect(layout.neighbor(of: .job(3), in: matrix, moving: .right, frames: frames) == .job(5))
        #expect(layout.neighbor(of: .job(5), in: .job(5), moving: .left, frames: frames) == .job(4))
        #expect(layout.neighbor(of: .job(1), in: .job(1), moving: .down, frames: frames) == nil)
    }
}
