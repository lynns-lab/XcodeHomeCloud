import AppKit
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

    @Test func preciseScrollingPansInBothAxesAndWheelNotchesZoom() throws {
        func scroll(_ unit: CGScrollEventUnit, x: Int32, y: Int32, momentum: CGMomentumScrollPhase = .none) throws -> NSEvent {
            let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: unit, wheelCount: 2,
                                             wheel1: y, wheel2: x, wheel3: 0))
            event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum.rawValue))
            return try #require(NSEvent(cgEvent: event))
        }
        var viewport = ActionJobLayout.Viewport()
        viewport.width = 548
        viewport.content = CGSize(width: 2000, height: 300)
        let job = CGRect(x: 0, y: 32, width: 260, height: 46)
        viewport.frames[.job(1)] = job
        let start = viewport.origin
        let pointer = CGPoint(x: start.x + 50, y: start.y + 25)
        viewport.scroll(with: try scroll(.pixel, x: -6, y: 8), at: pointer)
        #expect(viewport.scale == 0.25)
        #expect(viewport.origin == CGPoint(x: start.x - 6, y: start.y + 8))
        viewport.scroll(with: try scroll(.line, x: 0, y: 1), at: pointer)
        #expect(viewport.scale == 0.5)
        let zoomed = viewport.origin
        #expect(zoomed == CGPoint(x: pointer.x - 112, y: pointer.y - 34))
        viewport.scroll(with: try scroll(.pixel, x: 0, y: -200, momentum: .continuous), at: pointer)
        let origin = viewport.origin
        #expect(origin.x == zoomed.x && origin.y < zoomed.y)
        #expect(origin.y + job.midY * viewport.scale >= 37)
        viewport.scroll(with: try scroll(.pixel, x: 0, y: 0, momentum: .end), at: pointer)
        #expect(viewport.scale == 0.5)
        #expect(viewport.origin == origin)
    }

    @Test func zoomKeepsThePointUnderThePointerEvenAtTheLimits() {
        var viewport = ActionJobLayout.Viewport()
        viewport.width = 548
        viewport.content = CGSize(width: 2000, height: 300)
        #expect(viewport.scale == 0.25)
        let fitted = viewport.origin
        viewport.pan(by: CGSize(width: -25, height: 10))
        let pointer = CGPoint(x: viewport.origin.x + 200, y: viewport.origin.y + 50)
        viewport.zoom(to: 1.5, at: pointer)
        #expect(viewport.scale == 1)
        #expect(viewport.origin == CGPoint(x: pointer.x - 800, y: pointer.y - 200))
        viewport.zoom(to: 0, at: pointer)
        #expect(viewport.scale == 0.25)
        #expect(viewport.origin == CGPoint(x: pointer.x - 200, y: pointer.y - 50))
        #expect(!viewport.isFitted)
        viewport.fit()
        #expect(viewport.origin == fitted)
        #expect(viewport.isFitted)
    }

    @Test func fittingRecoveredDependenciesBringsAPannedGraphBackIntoView() {
        var viewport = ActionJobLayout.Viewport()
        viewport.content = CGSize(width: 600, height: 2000)
        viewport.width = 548
        viewport.zoom(to: 1)
        viewport.pan(by: CGSize(width: 0, height: -1200))
        viewport.content = CGSize(width: 2000, height: 160)
        #expect(viewport.isFitted)
        #expect(viewport.scale == 0.25)
    }

    @Test func zoomingBelowAWideWorkflowKeepsItsBottomEdgeInView() {
        var viewport = ActionJobLayout.Viewport()
        viewport.content = CGSize(width: 3000, height: 160)
        viewport.width = 798
        let bottom = viewport.origin.y + viewport.content.height * viewport.scale
        #expect(viewport.origin.y - 37 == viewport.height - 38 - bottom)
        viewport.zoom(to: 1, at: CGPoint(x: 350, y: 200))
        #expect(viewport.origin.y + viewport.content.height * viewport.scale == bottom)
    }

    @Test func zoomingIntoEmptySpaceBetweenBranchesRetainsAVisibleJob() {
        var viewport = ActionJobLayout.Viewport()
        viewport.content = CGSize(width: 3104, height: 188)
        viewport.width = 680
        viewport.frames = [
            .job(1): CGRect(x: 0, y: 110, width: 260, height: 46),
            .job(2): CGRect(x: 1264, y: 32, width: 260, height: 46)
        ]
        viewport.zoom(to: 1, at: CGPoint(x: 310, y: 200))
        let visible = CGRect(origin: .zero, size: CGSize(width: viewport.width, height: viewport.height))
        #expect(viewport.frames.values.contains {
            visible.contains($0.offsetBy(dx: viewport.origin.x, dy: viewport.origin.y))
        })
    }

    @Test func scrollingIntoAGapWithOnlyTheEdgeOfAJobVisibleRevealsIt() {
        var viewport = ActionJobLayout.Viewport()
        viewport.width = 548
        viewport.content = CGSize(width: 1524, height: 600)
        let job = CGRect(x: 0, y: 32, width: 260, height: 46)
        viewport.frames = [.job(1): job, .job(2): CGRect(x: 1264, y: 500, width: 260, height: 46)]
        viewport.zoom(to: 1)
        viewport.scroll(by: CGSize(width: -259, height: 0))
        #expect(!viewport.hasVisibleJob())
        viewport.keepJobVisible(near: nil)
        #expect(viewport.hasVisibleJob())
        #expect(viewport.origin.x == 24)
    }

    @Test func fitFollowsResizesAndMatrixExpansionUntilManualZoom() {
        var viewport = ActionJobLayout.Viewport()
        viewport.content = CGSize(width: 1000, height: 120)
        viewport.width = 1200
        #expect(viewport.scale == 1)
        viewport.width = 548
        #expect(viewport.scale == 0.5)
        viewport.zoom(to: viewport.scale + 0.25)
        let origin = viewport.origin
        #expect(origin.y - 37 == viewport.height - 38 - origin.y - viewport.content.height * viewport.scale)
        viewport.content.height = 2100
        #expect(viewport.scale == 0.75)
        #expect(viewport.origin == origin)
        viewport.fit()
        #expect(viewport.height == 600)
        #expect(viewport.scale == 0.25)
    }

    @Test func panningKeepsTheGraphInPlaceAsJobsStartShowingProgress() {
        var viewport = ActionJobLayout.Viewport()
        viewport.width = 548
        viewport.content = CGSize(width: 2000, height: 646)
        viewport.pan(by: .zero)
        #expect(viewport.isFitted)
        viewport.scroll(by: CGSize(width: -50, height: -100))
        let origin = viewport.origin
        viewport.content.height = 1046
        #expect(viewport.origin == origin)
        #expect(viewport.scale == 0.25)
    }

    @Test func selectingAnOffscreenJobRevealsItWithoutResettingZoom() {
        var viewport = ActionJobLayout.Viewport()
        viewport.content = CGSize(width: 2000, height: 1200)
        viewport.width = 548
        let fitted = viewport.origin
        viewport.zoom(to: 0.5)
        let job = CGRect(x: 1700, y: 1100, width: 260, height: 46)
        viewport.reveal(job)
        #expect(viewport.scale == 0.5)
        #expect(viewport.origin.x + job.maxX * viewport.scale == 524)
        #expect(viewport.origin.y + job.maxY * viewport.scale == 562)
        let origin = viewport.origin
        viewport.reveal(job)
        #expect(viewport.origin == origin)
        viewport.zoom(to: viewport.scale - 0.25)
        let visible = job.applying(CGAffineTransform(scaleX: viewport.scale, y: viewport.scale))
            .offsetBy(dx: viewport.origin.x, dy: viewport.origin.y)
        #expect(CGRect(x: 0, y: 0, width: viewport.width, height: viewport.height).contains(visible))
        viewport.reveal(CGRect(x: 0, y: 0, width: 260, height: 46))
        #expect(viewport.origin == fitted)
    }

    @Test func keepsTheListUnlessThereIsADependencyAndAMatchedJob() {
        let build = ActionJobGraph.Job(id: "build", jobIDs: [1], needs: [])
        let jobs = [job(1, "Build"), job(2, "Test")]
        #expect(ActionJobLayout(graph: nil, jobs: jobs) == nil)
        #expect(ActionJobLayout(graph: .unavailable("No workflow."), jobs: jobs) == nil)
        #expect(ActionJobLayout(graph: graph(), jobs: []) == nil)
        #expect(ActionJobLayout(graph: graph(build), jobs: [jobs[0]]) == nil)
        let independent = graph(build, .init(id: "test", jobIDs: [2], needs: []))
        #expect(ActionJobLayout(graph: independent, jobs: jobs) == nil)
        for ids: [Int64]? in [nil, []] {
            let root = ActionJobGraph.Job(id: "build", jobIDs: ids, needs: [])
            let test = ActionJobGraph.Job(id: "test", jobIDs: ids, needs: ["build"])
            #expect(ActionJobLayout(graph: graph(root, test), jobs: jobs) == nil)
            let lint = ActionJobGraph.Job(id: "lint", jobIDs: [3], needs: [])
            #expect(ActionJobLayout(graph: graph(root, test, lint), jobs: [job(3, "Lint")]) != nil)
        }
    }

    @Test func showsTheWholeWorkflowWhenOnlyTheFirstJobAppears() throws {
        let graph = graph(.init(id: "build", jobIDs: [1], needs: []),
                          .init(id: "test", jobIDs: [], needs: ["build"]),
                          .init(id: "publish", jobIDs: [], needs: ["test"]))
        let layout = try #require(ActionJobLayout(graph: graph, jobs: [job(1, "Build")]))
        let test = ActionJobLayout.Target.placeholder("test", .notStarted)
        let publish = ActionJobLayout.Target.placeholder("publish", .notStarted)
        try #require(layout.columns.map { $0.map(\.port) } == [[.job(1)], [test], [publish]])
        #expect(layout.edges == [.init(from: .job(1), to: test), .init(from: test, to: publish)])
        #expect(layout.columns[1].first?.rows.first?.needs == ["Build"])
        #expect(test.accessibilityValue(needs: ["Build"]) == "Needs Build.")
        #expect(layout.columns.last?.first?.rows.first?.needs == ["test"])
        #expect(layout.connected(to: test) == [.job(1), test, publish])
    }

    @Test func keepsBothEdgesOfAnUnmatchedJobInAChainWithoutCreatingAShortcut() throws {
        let jobs = [job(1, "Build"), job(2, "Test"), job(3, "Report"), job(4, "Publish")]
        func chain(report: [Int64]?) -> ActionJobGraph {
            graph(.init(id: "build", jobIDs: [1], needs: []),
                  .init(id: "test", jobIDs: [2], needs: ["build"]),
                  .init(id: "report", jobIDs: report, needs: ["test"]),
                  .init(id: "publish", jobIDs: [4], needs: ["report"]))
        }
        let full = try #require(ActionJobLayout(graph: chain(report: [3]), jobs: jobs))
        #expect(full.columns.map { $0.map(\.port) } == [[.job(1)], [.job(2)], [.job(3)], [.job(4)]])
        #expect(full.connected(to: .job(2)) == [.job(1), .job(2), .job(3)])
        let partial = try #require(ActionJobLayout(graph: chain(report: nil), jobs: jobs))
        let report = ActionJobLayout.Target.placeholder("report", .unmatched)
        #expect(partial.columns.map { $0.map(\.port) } == [[.job(1)], [.job(2)], [report], [.job(4)]])
        #expect(partial.unmatched.map(\.id) == [3])
        #expect(partial.edges == [.init(from: .job(1), to: .job(2)), .init(from: .job(2), to: report),
                                  .init(from: report, to: .job(4))])
        #expect(partial.connected(to: report) == [.job(2), report, .job(4)])
        let box = try #require(partial.columns[2].first?.rows.first)
        #expect(box.id.accessibilityValue(needs: box.needs) == "Jobs not matched. Needs Test.")
        #expect(report.accessibilityValue(needs: []) == "Jobs not matched.")
        #expect(partial.columns.last?.first?.rows.first?.needs == ["report"])
    }

    @Test func parallelJobsShareConnectionsAndKeepEveryDeclaredDependency() throws {
        let graph = graph(
            .init(id: "join", jobIDs: [4], needs: ["left", "right"]),
            .init(id: "publish", jobIDs: [], needs: ["root", "join"]),
            .init(id: "left", jobIDs: [3], needs: ["root"]),
            .init(id: "right", jobIDs: [2], needs: ["root"]),
            .init(id: "root", jobIDs: [1], needs: [])
        )
        let jobs = [job(1, "Build"), job(2, "Test"), job(3, "Lint"), job(4, "Package")]
        let layout = try #require(ActionJobLayout(graph: graph, jobs: jobs))
        let publish = ActionJobLayout.Target.placeholder("publish", .notStarted)
        #expect(layout.columns.map { $0.map(\.port) } == [[.job(1)], [.job(3)], [.job(4)], [publish]])
        #expect(layout.columns[1].first?.rows.map(\.id) == [.job(3), .job(2)])
        #expect(layout.port(for: .job(2)) == .job(3))
        let waiting = try #require(ActionJobLayout(graph: graph, jobs: jobs.filter { $0.id != 3 }))
        #expect(waiting.columns[1].first?.id == layout.columns[1].first?.id)
        #expect(waiting.port(for: .job(2)) == .placeholder("left", .notStarted))
        #expect(layout.connections == [.init(from: .job(3), to: .job(4)), .init(from: .job(4), to: publish),
                                       .init(from: .job(1), to: .job(3))])
        #expect(layout.edges == [.init(from: .job(3), to: .job(4)), .init(from: .job(2), to: .job(4)),
                                 .init(from: .job(1), to: publish), .init(from: .job(4), to: publish),
                                 .init(from: .job(1), to: .job(3)), .init(from: .job(1), to: .job(2))])
        #expect(layout.columns[2].first?.rows.first?.needs == ["Lint", "Test"])
        #expect(layout.columns.last?.first?.rows.first?.needs == ["Build", "Package"])
        #expect(layout.connected(to: .job(3)) == [.job(1), .job(3), .job(4)])
    }

    @Test func keepsTheSameRowsAndColumnsAsMatrixJobsAppear() throws {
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
        let lint = ActionJobLayout.Target.placeholder("lint", .notStarted)
        #expect(initial.columns.map { $0.map(\.port) } == [[.job(1)], [lint, .job(3)], [.job(4)]])
        #expect(initial.edges == [.init(from: .job(1), to: lint), .init(from: .job(1), to: .job(3)),
                                  .init(from: lint, to: .job(4))])
        #expect(initial.columns.last?.first?.rows.first?.needs == ["lint"])
        let first = job(2, "Lint (Swift)")
        let updated = try layout(late: [2], jobs: jobs + [first])
        #expect(updated.columns.map { $0.map(\.port) } == [[.job(1)], [.job(2), .job(3)], [.job(4)]])
        #expect(updated.edges.last == .init(from: .job(2), to: .job(4)))
        let matrix = try layout(late: [5, 2], jobs: [job(5, "Lint (YAML)"), first] + jobs)
        #expect(matrix.columns.map { $0.map(\.port) } == [[.job(1)], [.matrix("lint"), .job(3)], [.job(4)]])
        #expect(matrix.edges.last == .init(from: .matrix("lint"), to: .job(4)))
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
            let deploy = ActionJobLayout.Target.placeholder("deploy", .unmatched)
            try #require(layout.columns.map { $0.map(\.port) } == [[.job(1)], [.matrix("test"), .job(4)], [.job(5)], [deploy]])
            #expect(layout.unmatched.map(\.id) == [6, 7])
            #expect(layout.edges == [.init(from: .job(1), to: .matrix("test")), .init(from: .job(1), to: .job(4)),
                                     .init(from: .matrix("test"), to: .job(5)), .init(from: .job(5), to: deploy)])
            let matrix = try #require(layout.columns[1][0].rows.first)
            #expect(matrix.jobs.map(\.id) == [2, 3])
            #expect(matrix.summary == summary)
            #expect(layout.columns[2].first?.rows.first?.needs == ["test (iOS)", "test (macOS)"])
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
        let matrix = try #require(layout.columns[1].first?.rows.first)
        details.activate(matrix.id)
        #expect(details.selectedJobID == 1)
        #expect(details.expandedMatrices == ["test"])
        details.activate(.job(matrix.jobs[0].id))
        #expect(details.selectedJob?.id == 2)
        #expect(details.expandedMatrices == ["test"])
        let entry = try #require(details.dependencies(of: matrix.jobs[0].id)?.neededBy.last)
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

    @MainActor @Test func movesThroughPlaceholdersWithoutSelectingThem() async throws {
        let jobs = [job(1, "Build")]
        let graph = graph(.init(id: "build", jobIDs: [1], needs: []),
                          .init(id: "docs", jobIDs: nil, needs: ["build"]),
                          .init(id: "publish", jobIDs: [], needs: ["docs"]))
        let layout = try #require(ActionJobLayout(graph: graph, jobs: jobs))
        let details = ActionDetails()
        await details.watch { _ in .actionJobs(jobs, dependencies: graph) }
        let docs = ActionJobLayout.Target.placeholder("docs", .unmatched)
        let publish = ActionJobLayout.Target.placeholder("publish", .notStarted)
        let frames: [ActionJobLayout.Target: CGRect] = [
            .job(1): CGRect(x: 0, y: 0, width: 200, height: 50),
            docs: CGRect(x: 240, y: 0, width: 200, height: 50),
            publish: CGRect(x: 480, y: 0, width: 200, height: 50)
        ]
        #expect(layout.neighbor(of: .job(1), in: .job(1), moving: .right, frames: frames) == docs)
        #expect(layout.neighbor(of: docs, in: docs, moving: .right, frames: frames) == publish)
        #expect(layout.neighbor(of: publish, in: publish, moving: .left, frames: frames) == docs)
        for target in [docs, publish] {
            details.activate(target)
            #expect(details.selectedJobID == 1)
            #expect(details.expandedMatrices.isEmpty)
        }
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
            .job(4): CGRect(x: CGFloat(256).nextUp, y: 180, width: 168, height: 50),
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
