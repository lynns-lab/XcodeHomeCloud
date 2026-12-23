import Foundation
import Testing
@testable import XcodeRunnerHostApp

struct ActionJobGraphTests {
    private func job(_ id: Int64, _ name: String, skipped: Bool = false) -> ActionJob {
        ActionJob(id: id, name: name, status: skipped ? "completed" : "queued",
                  conclusion: skipped ? "skipped" : nil, htmlUrl: nil, steps: nil)
    }

    private let workflow = """
        name: CI
        on: [push, pull_request]

        jobs: # Workflow jobs
          prior-validation:
            name: 'Validate #1: it''s ready' # comment
            needs: []
            steps:
              - &select-xcode
                run: |
                  echo "not a job"
                  jobs:
                    hidden:
                      needs: missing
          release-tests:
            steps:
              - *select-xcode
          runtime-tests:
            needs: prior-validation
          consumer-tests:
            needs: [prior-validation]
          public-api-tests:
            needs:
              - prior-validation
          platform-builds:
            name: "Apple device SDK builds (${{ matrix.platforms }}, Xcode 27)"
            needs: [prior-validation, 'release-tests'] # both roots
            strategy:
              matrix:
                platforms:
                  - iOS tvOS
                  - "visionOS watchOS"
          simulator-tests:
            needs:
            - "prior-validation"
            - release-tests
          validated-tree:
            if: >-
              always() &&
              needs: ignored
            needs:
              - prior-validation
              - release-tests
              - runtime-tests
              - consumer-tests
              - public-api-tests
              - platform-builds
              - simulator-tests
        """

    @Test func readsAllDirectNeedsWithoutReadingStepsOrFoldedValues() throws {
        let definitions = try WorkflowJobDefinitions.read(workflow.replacingOccurrences(of: "\n", with: "\r\n"))
        #expect(definitions.map(\.id) == ["prior-validation", "release-tests", "runtime-tests", "consumer-tests",
                                         "public-api-tests", "platform-builds", "simulator-tests", "validated-tree"])
        #expect(definitions.map(\.needs).flatMap { $0 }.count == 14)
        #expect(definitions.first?.name == "Validate #1: it's ready")
        #expect(definitions[1].name == nil)
        #expect(definitions[2...4].allSatisfy { $0.needs == ["prior-validation"] })
        #expect(definitions[5...6].allSatisfy { $0.needs == ["prior-validation", "release-tests"] })
        #expect(definitions.last?.needs == definitions.dropLast().map(\.id))
        let jobs = [job(7, "Apple device SDK builds (iOS tvOS, Xcode 27)"),
                    job(8, "Apple device SDK builds (visionOS watchOS, Xcode 27)"),
                    job(9, "validated-tree"), job(1, "Validate #1: it's ready")]
        let graph = ActionJobGraph.resolve(definitions: definitions, jobs: jobs)
        #expect(graph.jobs[5].jobIDs == [7, 8])
        #expect(graph.jobs[1].jobIDs == [])
        #expect(graph.reason == nil)
        #expect(graph.jobs.map(\.needs) == definitions.map(\.needs))
    }

    @Test(arguments: [
        "jobs: &jobs\n  build:\n    name: Build",
        "jobs: *jobs",
        "jobs:\n  build: &job\n    name: Build",
        "jobs:\n  build: *job",
        "jobs:\n  build: !job\n    name: Build",
        "jobs:\n  build:\n    <<: *job\n    name: Build",
        "jobs:\n  build:\n    name: Build\n  build:\n    name: Test",
        "jobs:\n  build:\n    name: Build\n    name: Test",
        "jobs:\n  build:\n    needs: absent",
        "jobs:\n  build:\n    needs: test\n  test:\n    needs: build",
        "jobs:\n  build:\n    name: Build\n---\njobs:\n  test:\n    name: Test",
        "jobs:\n  build:\n    name: 'unclosed",
        "jobs:\n  build:\n    name: |\n      Build",
        "jobs:\n  build:\n    name: Test\n      continued",
        "jobs:\n  build:\n    name: null",
        "jobs:\n  build:\n    runs-on: macos\n      needs: hidden",
        "jobs:\n  build:\n    if: 'unclosed\n    needs: ignored",
        "jobs:\n  build:\n    name: *name",
        "jobs:\n  build:\n    needs: [test\n  test:\n    name: Test",
        "jobs:\n  build:\n    needs: ${{ inputs.jobs }}",
        "jobs:\n  build:\n    needs: []\n      - test",
        "jobs:\n  build:\n    needs: *needs",
        "jobs:\n  build:\n    needs:\n      - test\n        - release",
        "jobs:\n  build:\n    runs-on: macos\n   test:\n    name: Test"
    ])
    func rejectsUncertainStructureAndInvalidDependencies(yaml: String) {
        #expect(throws: WorkflowJobDefinitions.Unsupported.self) { try WorkflowJobDefinitions.read(yaml) }
    }

    @Test func matchesOnlyExactNamesAndSkippedUnevaluatedExpressions() throws {
        let definitions = try WorkflowJobDefinitions.read("""
            jobs:
              build:
                runs-on: macos
              check:
                name: Test
                needs: build
              publish:
                name: Deploy ${{ github.ref }}
                needs: check
            """)
        let skipped = job(4, "Deploy ${{ github.ref }}", skipped: true)
        let jobs = [job(1, "build"), job(2, "Test"), job(3, "Test (macOS)"), skipped, job(5, "Build")]
        for list in [jobs, Array(jobs.reversed())] {
            let graph = ActionJobGraph.resolve(definitions: definitions, jobs: list)
            #expect(graph.jobs.map(\.jobIDs) == [[1], [2], [4]])
            #expect(graph.reason != nil)
        }
        let dynamic = ActionJobGraph.resolve(definitions: definitions, jobs: [job(1, "Deploy main")])
        #expect(dynamic.jobs.last?.jobIDs == nil)
    }

    @Test func omitsDuplicateNamesAndPossibleMatchesForDynamicNames() throws {
        let definitions = try WorkflowJobDefinitions.read("""
            jobs:
              first:
                name: Same
              second:
                name: Same
              fixed:
                name: Test macOS
              dynamic:
                name: Test ${{ format('{0}', inputs.platform) }}
              unique:
                name: Build
            """)
        let graph = ActionJobGraph.resolve(definitions: definitions, jobs: [job(1, "Same"), job(2, "Test macOS"), job(3, "Build")])
        #expect(graph.jobs.map(\.jobIDs) == [nil, nil, nil, nil, [3]])
        #expect(graph.reason == "The coordinator couldn’t match every job name uniquely.")
        let duplicates = ActionJobGraph.resolve(definitions: definitions, jobs: [job(4, "Build"), job(5, "Build")])
        #expect(duplicates.jobs.last?.jobIDs == nil)
    }

    @Test func enumeratesOnlyTheDeclaredMatrixValuesAndKeepsUnambiguousRows() throws {
        let definitions = try WorkflowJobDefinitions.read("""
            jobs:
              test:
                strategy:
                  matrix:
                    os: [macOS, 'iOS']
                    mode: [debug, "release"]
              check:
                name: Test ${{ matrix.os }}!
                strategy:
                  matrix:
                    os: [macOS, iOS]
              fixed:
                name: Test iOS!
            """)
        let jobs = [job(1, "test (iOS, debug)"), job(2, "test (macOS, release)"), job(3, "test (macOS)"),
                    job(4, "Test iOS!"), job(5, "Test macOS!"), job(6, "Test tvOS!")]
        for list in [jobs, Array(jobs.reversed())] {
            let graph = ActionJobGraph.resolve(definitions: definitions, jobs: list)
            #expect(graph.jobs.first?.jobIDs?.sorted() == [1, 2])
            #expect(graph.jobs[1].jobIDs == [5])
            #expect(graph.jobs[2].jobIDs == nil)
            #expect(graph.reason != nil)
        }
    }

    @Test func matchesAnUnnamedMatrixByIDOnlyWhenSkippedAndUnambiguous() throws {
        let yaml = """
            jobs:
              build:
                strategy:
                  matrix:
                    os: [macOS, iOS]
              test:
                needs: build
            """
        let definitions = try WorkflowJobDefinitions.read(yaml)
        let jobs = [job(1, "build", skipped: true), job(2, "test")]
        let graph = ActionJobGraph.resolve(definitions: definitions, jobs: jobs)
        #expect(graph.jobs.map(\.jobIDs) == [[1], [2]])
        #expect(graph.reason == nil)
        #expect(ActionJobDependencies(selected: 2, graph: graph, jobs: jobs)?.needs.first?.job?.id == 1)

        let queued = ActionJobGraph.resolve(definitions: definitions, jobs: [job(1, "build")])
        #expect(queued.jobs.first?.jobIDs == [])
        let overlapping = try WorkflowJobDefinitions.read(yaml + "\n  other:\n    name: build")
        let ambiguous = ActionJobGraph.resolve(definitions: overlapping, jobs: jobs)
        #expect(ambiguous.jobs.map(\.jobIDs) == [nil, [2], nil])
    }

    @Test(arguments: [
        "matrix: ${{ fromJSON(inputs.matrix) }}",
        "matrix:\n        os: [macOS]\n        include:\n          - os: iOS",
        "matrix:\n        os: [macOS]\n        exclude:\n          - os: iOS",
        "matrix:\n        os: [macOS, 42]",
        "matrix:\n        os: ['${{ inputs.os }}']",
        "matrix:\n        os: [macOS, a, b, c, d, e, f]\n        b: [a, b, c, d, e, f, g]\n        c: [a, b, c, d, e, f, g]"
    ])
    func skipsUnsupportedMatricesAndReusableWorkflows(matrix: String) throws {
        let definitions = try WorkflowJobDefinitions.read("""
            jobs:
              test:
                name: Test ${{ matrix.os }}
                strategy:
                  \(matrix)
              call:
                uses: ./.github/workflows/reusable.yml
              build:
                runs-on: macos
            """)
        let graph = ActionJobGraph.resolve(definitions: definitions,
                                           jobs: [job(1, "Test macOS"), job(2, "call / check"), job(3, "build"), job(4, "call")])
        #expect(graph.jobs.map(\.jobIDs) == [nil, nil, [3]])
        #expect(graph.reason != nil)
    }

    @Test func anIndependentJobCannotExpandASkippedWorkflow() throws {
        let definitions = try WorkflowJobDefinitions.read("""
            jobs:
              tests:
                name: Tests
                uses: ./.github/workflows/tests.yml
              docs:
                name: Tests / Docs
            """)
        let call = try #require(definitions.first)
        let docs = job(1, "Tests / Docs")
        #expect(ActionJobGraph.childJobs(for: call, in: definitions, jobs: [docs]).isEmpty)
        #expect(ActionJobGraph.childJobs(for: call, in: [call], jobs: [docs, job(2, "Tests", skipped: true)]).isEmpty)
        let children = try WorkflowJobDefinitions.read("jobs:\n  check:\n    name: Check")
        #expect(!ActionJobGraph.matches(children, jobs: [job(1, "Docs")]))
    }

    @Test func duplicateNamesIdentifyTheWorkflowButNotIndividualJobs() throws {
        let children = try WorkflowJobDefinitions.read("jobs:\n  one:\n    name: Build\n  two:\n    name: Build")
        let jobs = [job(1, "Build"), job(2, "Build")]
        #expect(ActionJobGraph.matches(children, jobs: jobs))
        #expect(ActionJobGraph.resolve(definitions: children, jobs: jobs).jobs.map(\.jobIDs) == [nil, nil])
    }

    @Test func enumeratedMatrixDoesNotHideASkippedMatrixInACalledWorkflow() throws {
        let definitions = try WorkflowJobDefinitions.read("""
            jobs:
              ci:
                uses: ./.github/workflows/ci.yml
              platforms:
                name: ${{ matrix.os }}
                strategy:
                  matrix:
                    os: [macOS, iOS]
            """)
        let children = try WorkflowJobDefinitions.read("""
            jobs:
              test:
                strategy:
                  matrix:
                    os: [macOS, iOS]
            """)
        let call = try #require(definitions.first)
        let jobs = [job(1, "ci / test", skipped: true), job(2, "iOS")]
        let candidates = ActionJobGraph.childJobs(for: call, in: definitions, jobs: jobs)
        #expect(ActionJobGraph.matches(children, jobs: candidates))
    }

    @Test func omitsNamesThatCouldComeFromAReusableWorkflowMatrix() throws {
        let definitions = try WorkflowJobDefinitions.read("""
            jobs:
              call:
                strategy:
                  matrix:
                    os: [macOS, iOS]
                uses: ./.github/workflows/reusable.yml
              other:
                name: call (macOS) / check
                needs: callback
              callback:
                runs-on: macos
            """)
        let jobs = [job(1, "call (macOS) / check"), job(2, "callback")]
        let graph = ActionJobGraph.resolve(definitions: definitions, jobs: jobs)
        #expect(graph.jobs.map(\.jobIDs) == [nil, nil, [2]])
    }

    @MainActor @Test func selectingDependenciesFollowsMatrixJobsAndKeepsSelectionAcrossRefreshes() async throws {
        let definitions = try WorkflowJobDefinitions.read(workflow)
        let first = job(7, "Apple device SDK builds (iOS tvOS, Xcode 27)")
        let second = job(8, "Apple device SDK builds (visionOS watchOS, Xcode 27)")
        let last = job(9, "validated-tree")
        let jobs = [last, first, second]
        let details = ActionDetails()
        await details.watch(attempt: 1) { _ in .actionJobs(jobs, dependencies: .resolve(definitions: definitions, jobs: jobs)) }
        let needs = try #require(details.dependencies(of: last.id)?.needs)
        #expect(needs.compactMap { $0.job?.id } == [7, 8])
        let absent = try #require(needs.first)
        #expect(absent.workflowID == "prior-validation" && absent.job == nil)
        details.selectDependency(absent)
        #expect(details.selectedJobID == last.id)
        let matrix = try #require(needs.first { $0.job?.id == second.id })
        details.selectDependency(matrix)
        #expect(details.selectedJobID == second.id)
        #expect(details.dependencies(of: second.id)?.needs.map(\.workflowID) == ["prior-validation", "release-tests"])
        let updated = [first, second, last, job(1, "Validate #1: it's ready")]
        await details.watch(attempt: 1) { _ in .actionJobs(updated, dependencies: .resolve(definitions: definitions, jobs: updated)) }
        #expect(details.selectedJobID == second.id)
        #expect(details.dependencies(of: second.id)?.needs.first?.job?.id == 1)
        let dependent = try #require(details.dependencies(of: second.id)?.neededBy.first)
        details.selectDependency(dependent)
        #expect(details.selectedJobID == last.id)
        await details.watch(attempt: 1) { _ in .actionJobs(jobs) }
        #expect(details.dependencies(of: last.id) == nil && details.dependencies == nil)
    }

    @MainActor @Test func independentJobsKeepTheirDetailsOnFailureAndClearThemForANewAttempt() async throws {
        let definitions = try WorkflowJobDefinitions.read("""
            jobs:
              checks:
                name: Tests, CLI and host
                runs-on: [self-hosted, macOS]
                steps:
                  - run: |
                      echo 'Checks'
            """)
        let jobs = [job(1, "Tests, CLI and host")]
        let details = ActionDetails()
        await details.watch(attempt: 1) { _ in .actionJobs(jobs, dependencies: .resolve(definitions: definitions, jobs: jobs)) }
        #expect(details.dependencies(of: 1)?.needs.isEmpty == true)
        #expect(details.dependencies(of: 1)?.neededBy.isEmpty == true)
        await details.watch(attempt: 1, sleepUntil: { _ in throw CancellationError() }) { _ in
            throw HostLinkError.unexpectedReply
        }
        #expect(details.failure != nil && details.selectedJobID == 1 && details.dependencies(of: 1) != nil)
        await details.watch(attempt: 2) { _ in
            #expect(details.selectedJobID == nil && details.dependencies == nil)
            return .actionJobs([])
        }
    }

    @MainActor @Test func unmatchedOrUnreadableJobsKeepDetailsWithoutDependencyRows() async throws {
        let details = ActionDetails()
        let jobs = [job(1, "Renamed")]
        let definitions = try WorkflowJobDefinitions.read(workflow)
        await details.watch { _ in .actionJobs(jobs, dependencies: .resolve(definitions: definitions, jobs: jobs)) }
        #expect(details.dependencies(of: 1) == nil)
        await details.watch { _ in .actionJobs(jobs, dependencies: .unavailable(GitHubClient.WorkflowFailure.missing.rawValue)) }
        #expect(details.selectedJob?.name == "Renamed")
        #expect(details.dependencies(of: 1) == nil)
        #expect(details.dependencies?.reason == "GitHub couldn’t find the workflow file at this commit.")
    }
}
