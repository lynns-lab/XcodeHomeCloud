#!/usr/bin/env python3
"""Verify compilation-cache reuse across DerivedData and, when mapped, relocated checkouts."""
import argparse
import concurrent.futures
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time

REPO = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument("executable", type=Path)
args = parser.parse_args()


def replace(path, old, new):
    text = path.read_text()
    assert old in text, (path, old)
    path.write_text(text.replace(old, new))


def hosted_sharing(root, tool):
    # Give the package a pinned Git dependency so this exercises the real client
    # package workspace as well as a CI job's explicit source-packages directory.
    dependency = root / "FixtureDependency"
    source = dependency / "Sources/FixtureDependency"
    source.mkdir(parents=True)
    (dependency / "Package.swift").write_text("""// swift-tools-version: 6.4
import PackageDescription
let package = Package(name: "FixtureDependency",
    products: [.library(name: "FixtureDependency", targets: ["FixtureDependency"])],
    targets: [.target(name: "FixtureDependency", dependencies: ["CFixture"]), .target(name: "CFixture")])
""")
    clang = dependency / "Sources/CFixture"
    (clang / "include").mkdir(parents=True)
    (clang / "include/CFixture.h").write_text("const char *fixture_file(void);\n")
    (clang / "Fixture.c").write_text('#include "CFixture.h"\nconst char *fixture_file(void) { return __FILE__; }\n')
    (source / "Value.swift").write_text("""import CFixture
public let fixtureValue = 17
public let fixturePaths = [#filePath, String(cString: fixture_file())]
""")
    for arguments in (["init", "-q"], ["add", "."], ["commit", "-qm", "Fixture"], ["tag", "1.0.0"]):
        subprocess.run(["git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", *arguments],
                       cwd=dependency, check=True, capture_output=True)
    package = root / "template/BuildProbe"
    shutil.copytree(REPO / "Tests/Fixtures/BuildProbe", package, ignore=shutil.ignore_patterns(".build", ".swiftpm"))
    location = json.dumps(str(dependency), ensure_ascii=False)
    replace(package / "Package.swift", "    targets: [",
            f'    dependencies: [.package(url: {location}, from: "1.0.0")],\n    targets: [')
    replace(package / "Package.swift", 'dependencies: ["BuildProbe"]',
            'dependencies: ["BuildProbe", "FixtureDependency"]')
    replace(package / "Tests/BuildProbeTests/BuildProbeTests.swift", "import BuildProbe",
            "import BuildProbe\nimport FixtureDependency")
    replace(package / "Tests/BuildProbeTests/BuildProbeTests.swift", "#expect(doubled(4) == 8)",
            """#expect(doubled(4) == 8)
    #expect(fixtureValue == 17)
    if ProcessInfo.processInfo.environment["PROBE_MODE"] == "source" {
        for path in fixturePaths { #expect(FileManager.default.fileExists(atPath: path)) }
    }""")
    subprocess.run(["xcrun", "swift", "package", "--disable-dependency-cache", "resolve"],
                   cwd=package, check=True, stdout=subprocess.DEVNULL, timeout=180)

    host, storage = root / "Host", root / "Storage"
    (storage / "Build").mkdir(parents=True)
    work = storage / "Work"
    work.mkdir()
    subprocess.run([tool, "pool", "configure", "--pool-directory", str(host / "Pool"),
                    "--maximum-concurrent-jobs", "2"], check=True, capture_output=True)
    environment = {**os.environ, "XCODE_RUNNER_HOST_ROOT": str(host),
                   "XCODE_RUNNER_HOST_STORAGE_DIRECTORY": str(storage)}
    # Use the same Xcode build service in every job, including a clean workflow environment.
    for key in ("XCBBUILDSERVICE_PATH", "SWBBUILDSERVICE_PATH", "XCODE_RUNNER_GITHUB_JOB",
                "XCODE_RUNNER_WORKFLOW_DIRECTORY", "XCODE_RUNNER_REMOTE_OPERATION_LEASE",
                "XCODE_RUNNER_CACHE_SOCKET", "XCODE_RUNNER_PUBLIC_CACHE",
                "XCODE_RUNNER_CLIENT_CACHE_NAMESPACE", "XCODE_RUNNER_CLIENT_CHECKOUT", "XCODE_RUNNER_PACKAGE_WORKSPACES"):
        environment.pop(key, None)

    def run(name, checkout, repository, kind, legacy=False, test_mode=None, actions_workspace=None):
        if not checkout.exists():
            shutil.copytree(package, checkout / "BuildProbe", ignore=shutil.ignore_patterns(".build", ".swiftpm"))
        env = environment.copy()
        options = []
        xcode_options = ["-disablePackageRepositoryCache", "-onlyUsePackageVersionsFromResolvedFile",
                         "-parallel-testing-enabled", "NO", "-jobs", "2"]
        if kind == "actions":
            # actions/checkout with a path places the Git root below GITHUB_WORKSPACE.
            if actions_workspace is None:
                subprocess.run(["git", "init", "-q"], cwd=checkout, check=True, capture_output=True)
            env.update(GITHUB_WORKSPACE=str(actions_workspace or checkout.parent), GITHUB_REPOSITORY_ID=repository,
                       GITHUB_ACTIONS="true", CI="true")
            if legacy:
                packages = root / name / "SourcePackages"
                options += ["--derived-data", str(root / name / "DerivedData")]
                options += ["--prefix-mapping", f"{checkout}=/^xcodeRunnerRepository",
                            "--prefix-mapping", f"{packages}=/^xcodeRunnerPackages"]
                xcode_options += ["-clonedSourcePackagesDirPath", str(packages)]
            elif not test_mode:
                options += ["--warm-cache"]
                xcode_options.append("-quiet")
            else:
                options += ["--derived-data", "RelativeDerivedData"]
                xcode_options += ["-clonedSourcePackagesDirPath", "RelativePackages"]
        else:
            env["XCODE_RUNNER_CLIENT_CACHE_NAMESPACE"] = repository
            if kind == "workflow":
                scratch = work / name
                scratch.mkdir()
                env.update(GITHUB_WORKSPACE=str(checkout), XCODE_RUNNER_WORKFLOW_DIRECTORY=str(scratch))
            else:
                env.update(XCODE_RUNNER_CLIENT_CHECKOUT=str(checkout),
                           XCODE_RUNNER_PACKAGE_WORKSPACES=str(storage / "RemotePackages" / name))
        if test_mode:
            options += ["--environment", "TEST_RUNNER_PROBE_MODE=" + test_mode]
        if test_mode == "checkout":
            options += ["--test-source-root-variable", "PROBE_CHECKOUT",
                        "--environment", "TEST_RUNNER_PROBE_EXPECTED_CHECKOUT=" + str(checkout)]
        if test_mode == "source":
            options += ["--no-map-source-directory"]
        result = subprocess.run([tool, "test" if test_mode else "build-for-testing",
                                 "--package", ".", "--scheme", "BuildProbe", "--cache-diagnostics",
                                 "--destination", "platform=macOS,arch=arm64", *options, "--", *xcode_options],
                                cwd=checkout / "BuildProbe", env=env, capture_output=True, text=True, timeout=300)
        log = result.stdout
        errors = [line for line in log.splitlines() if "error:" in line or "Expectation failed" in line]
        assert result.returncode == 0, (name, result.stderr, errors, log[-4000:])
        if "--warm-cache" in options:
            path = Path(next(line.removeprefix("Log: ") for line in log.splitlines() if line.startswith("Log: ")))
            assert not (path.parent / "DerivedData").exists(), name
            assert (path.parent / "Results.xcresult").is_dir(), name
            assert "cacheable task" in log and "SwiftCompile" not in log, log[-500:]
            log = path.read_text()
        assert str(storage / "CompilationCache" / repository) in log, name
        if test_mode:
            assert "Test controlledPayload() passed" in log, log[-4000:]
        lines = log.splitlines()
        return {"name": name, "hitNotes": log.lower().count("replay cache hit"),
                "missNotes": log.lower().count("replay cache miss"),
                "hits": lines.count("Cache hit"), "misses": lines.count("Cache miss")}

    def seed_obsolete(repository):
        obsolete = storage / "CompilationCache" / repository / "builtin" / "corrupt.0.v1.7"
        obsolete.mkdir()
        (obsolete / "cleanup-probe").write_text("obsolete")
        return obsolete

    def check_staged(obsolete):
        queue = obsolete.parents[1] / ".obsolete-generations"
        assert not obsolete.exists(), obsolete
        assert [marker.read_text() for marker in queue.glob("*/cleanup-probe")] == ["obsolete"], queue

    actions = run("actions-explicit", work / "actions" / "checkout", "101", "actions", legacy=True)
    warm = run("actions-warm", work / "Warm" / "checkout", "303", "actions")
    warmed = run("after-warm", work / "Other" / "checkout", "303", "direct", test_mode="checkout")
    client_obsolete = seed_obsolete("101")
    client = run("client-test", work / "Remote" / "clone1" / "1" / "Checkout", "101", "direct",
                    test_mode="checkout")
    check_staged(client_obsolete)
    direct = run("client-first", work / "Remote" / "clone2" / "2" / "AnotherCheckout", "202", "direct")
    actions_obsolete = seed_obsolete("202")
    actions_checkout = work / "actions2" / "checkout"
    reverse = run("actions-default", actions_checkout, "202", "actions", test_mode="checkout")
    check_staged(actions_obsolete)
    separate_worktree = work / "RunnerTemp" / "worktree"
    separate_worktree.parent.mkdir()
    for arguments in (["add", "BuildProbe/Package.swift", "BuildProbe/Package.resolved", "BuildProbe/Sources", "BuildProbe/Tests"],
                      ["commit", "-qm", "Fixture"], ["worktree", "add", "--detach", str(separate_worktree)]):
        subprocess.run(["git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", *arguments],
                       cwd=actions_checkout, check=True, capture_output=True)
    outside = run("actions-external-worktree", separate_worktree, "202", "actions", test_mode="checkout",
                  actions_workspace=actions_checkout)
    workflow = run("workflow", work / "Remote" / "clone3" / "3" / "WorkflowCheckout", "101", "workflow")
    relocated = run("client-relocated", work / "Remote" / "clone4" / "4" / "RelocatedCheckout", "101", "direct")
    opted_out = run("client-unmapped", work / "Remote" / "clone5" / "5" / "UnmappedCheckout", "101", "direct",
                    test_mode="source")
    workflow_opted_out = run("workflow-unmapped", work / "Remote" / "clone6" / "6" / "WorkflowCheckout", "101", "workflow",
                             test_mode="source")
    private = run("private-direct", work / "Remote" / "private" / "1" / "Checkout", "remote-abc", "direct")
    private_moved = run("private-moved", work / "Remote" / "private" / "2" / "Checkout", "remote-abc", "direct")
    private_workflow = run("private-workflow", work / "Remote" / "private" / "3" / "Checkout", "remote-abc", "workflow")
    runs = [actions, warm, warmed, client, direct, reverse, outside, workflow, relocated, opted_out, workflow_opted_out,
            private, private_moved, private_workflow]
    assert warm["missNotes"] > 0 and actions["missNotes"] > 0 and direct["missNotes"] > 0 and private["missNotes"] > 0, runs
    assert all(r["hitNotes"] > 0 and r["missNotes"] == 0 for r in (warmed, client, reverse, outside, workflow, relocated, private_moved, private_workflow)), runs
    assert opted_out["missNotes"] > 0, runs
    return runs


def main():
    with tempfile.TemporaryDirectory(prefix="XcodeRunner Cache ") as temporary:
        root = Path(temporary)
        subprocess.run([str(args.executable.resolve()), "pool", "configure",
                        "--pool-directory", str(root / "pool"), "--maximum-concurrent-jobs", "2"],
                       check=True, capture_output=True)

        def run(name, sharing="source", changed=False, checkout=None):
            package = root / (checkout or name) / "BuildProbe"
            if not package.exists():
                shutil.copytree(REPO / "Tests/Fixtures/BuildProbe", package,
                                ignore=shutil.ignore_patterns(".build", ".swiftpm"))
            if changed:
                # The expected 12 detects a replayed C object only when both edits apply.
                replace(package / "Sources/CProbe/CProbe.c", "value * 2", "value * 3")
                replace(package / "Tests/BuildProbeTests/BuildProbeTests.swift",
                        "doubled(4) == 8", "doubled(4) == 12")
            if sharing == "source":
                options = ["--map-source-directory", "--prefix-mapping",
                           str((package / "Sources").resolve()) + "=/^xcodeRunnerFixtureSources"]
            elif sharing == "link":
                # The mapping names the checkout through a symbolic link the compiler never sees.
                link = root / (name + "-link")
                link.symlink_to(package)
                options = ["--prefix-mapping", str(link) + "=/^xcodeRunnerFixture"]
            else:
                # Only the same path shares entries, and the test opens its own file through #filePath.
                options = ["--environment", "TEST_RUNNER_PROBE_MODE=source"]
            output = root / name / "output"
            # The runner creates the output directory but not its ancestors.
            output.parent.mkdir(exist_ok=True)
            log = root / (name + ".log")
            start = time.monotonic()
            with log.open("w") as handle:
                result = subprocess.run([
                    str(args.executable.resolve()), "test" if changed or sharing is None else "build-for-testing",
                    "--package", str(package), "--scheme", "BuildProbe",
                    "--destination", "platform=macOS,arch=arm64",
                    "--output-directory", str(output),
                    "--pool-directory", str(root / "pool"),
                    "--compilation-cache", str(root / "cas"), "--cache-diagnostics", *options,
                    "--", "-parallel-testing-enabled", "NO", "-jobs", "4",
                ], stdout=handle, stderr=subprocess.STDOUT, timeout=600)
            text = log.read_text().lower()
            errors = [line for line in log.read_text().splitlines() if "error:" in line.lower()]
            assert result.returncode == 0, (name, errors, log.read_text()[-2000:])
            if changed:
                # A zero exit status does not show that the test checking the new C result ran.
                assert "Test countsAndCallsClangTarget() passed" in log.read_text(), log.read_text()[-2000:]
            # Xcode may print a remark more than once: these are note counts, not task counts.
            return {"name": name, "seconds": round(time.monotonic() - start, 2),
                    "hitNotes": text.count("replay cache hit"),
                    "missNotes": text.count("replay cache miss")}

        cold = run("cold")
        assert cold["missNotes"] > 0, cold
        relocated = run("relocated")
        assert relocated["hitNotes"] > 0 and relocated["missNotes"] == 0, relocated
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            parallel = list(pool.map(run, ["parallel-a", "parallel-b"]))
        assert all(r["hitNotes"] > 0 and r["missNotes"] == 0 for r in parallel), parallel
        changed = run("changed", changed=True)
        # The passing C test is the evidence; misses also come from the edited Swift test.
        assert changed["missNotes"] > 0, "Changed compiler input incorrectly produced only cache hits"
        unmapped = run("unmapped", sharing=None)
        repeated = run("repeated", sharing=None, checkout="unmapped")
        assert repeated["hitNotes"] > 0 and repeated["missNotes"] == 0, repeated
        run("linked", sharing="link")
        relinked = run("relinked", sharing="link")
        assert relinked["hitNotes"] > 0 and relinked["missNotes"] == 0, relinked
        hosted = hosted_sharing(root, str(args.executable.resolve()))
        print(json.dumps({"passed": True,
                          "runs": [cold, relocated, *parallel, changed, unmapped, repeated, relinked, *hosted],
                          "fixture": "Swift, Clang, SDK Observation macro; stable BuildProbe package identity"}))


if __name__ == "__main__":
    main()
