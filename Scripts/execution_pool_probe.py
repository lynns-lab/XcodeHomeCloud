"""Build the separate-process probes against the production Swift package."""
from pathlib import Path
import json
import os
import shutil
import subprocess

REPO = Path(__file__).resolve().parents[1]


def build_probe(package, product, *, scheme=None, locked=False):
    # SwiftPM's swift build does not use the Xcode compilation cache. In CI
    # use the package tests' path mappings, with separate DerivedData per probe.
    if temporary := os.environ.get("XCODE_RUNNER_CI_TEMP"):
        root = Path(temporary)
        derived = root / product / "DerivedData"
        subprocess.run([
            root / "bin/xcode-runner", "build", "--local", "--package", package,
            "--scheme", scheme or product, "--destination", "platform=macOS,arch=arm64",
            "--pool-directory", root / "Pool", "--derived-data", derived,
            "--output-directory", root / product,
            *([] if os.environ.get("XCODE_RUNNER_CACHE_CONFIG") else ["--compilation-cache", root / "PackageCAS"]),
            "--map-source-directory", "--cache-diagnostics",
            "--", "-configuration", "Debug", "-jobs", "3",
            "-onlyUsePackageVersionsFromResolvedFile", "-skipMacroValidation",
        ], check=True)
        return derived / "Build/Products/Debug" / product

    arguments = ["xcrun", "swift", "build", "--package-path", package]
    if locked:
        arguments.extend(["--scratch-path", package / "Build", "--disable-automatic-resolution"])
    subprocess.run([*arguments, "--product", product], check=True)
    products = subprocess.check_output([*arguments, "--show-bin-path"], text=True)
    return Path(products.strip()) / product


def build_execution_pool_probe(destination):
    if temporary := os.environ.get("XCODE_RUNNER_CI_TEMP"):
        # The three checks run sequentially in one guest. Publish only a successful build.
        probe = Path(temporary) / "bin/execution-pool-probe"
        if not probe.is_file():
            _build_execution_pool_probe().replace(probe)
    else:
        probe = _build_execution_pool_probe()
    shutil.copy2(probe, destination)


def _build_execution_pool_probe():
    package = REPO / ".build/ExecutionPoolProbe"
    sources = package / "Sources"
    sources.mkdir(parents=True, exist_ok=True)
    manifest = '''// swift-tools-version: 6.4
import PackageDescription
let package = Package(
    name: "ExecutionPoolProbe",
    platforms: [.macOS(.v26)],
    dependencies: [.package(path: %s)],
    targets: [.executableTarget(
        name: "execution-pool-probe",
        dependencies: [.product(name: "XcodeRunnerKit", package: %s)],
        path: "Sources", sources: ["ExecutionPoolProbe.swift"]
    )]
)
''' % (json.dumps(str(REPO), ensure_ascii=False), json.dumps(REPO.name, ensure_ascii=False))
    manifest_path = package / "Package.swift"
    if not manifest_path.exists() or manifest_path.read_text() != manifest:
        manifest_path.write_text(manifest)
    shutil.copy2(REPO / "Tests/Fixtures/ExecutionPoolProbe.swift", sources)
    shutil.copy2(REPO / "Package.resolved", package)
    return build_probe(package, "execution-pool-probe", scheme="ExecutionPoolProbe", locked=True)
