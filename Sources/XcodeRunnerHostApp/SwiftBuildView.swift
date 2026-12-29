import AppKit
import Observation
import ParameterStoreKit
import SwiftUI
import XcodeRunnerHostProtocol

struct SwiftBuildSelection: Equatable {
    enum Mode { case defaults, github }
    var mode: Mode
    var repository: String
    var latest: Bool
    var tag: String
    var asset: String

    init(_ options: HostJobOptions?) {
        let release = options?.swiftBuild
        let source = options?.swiftBuildSource
        mode = release == nil ? .defaults : .github
        repository = source?.repository ?? ""
        latest = release == nil
        tag = release?.version ?? ""
        asset = source?.asset ?? ""
    }

    var repositoryName: String { repository.trimmingCharacters(in: .whitespacesAndNewlines) }
    var releaseTag: String? { latest ? nil : tag.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canBrowse: Bool { !repositoryName.isEmpty && releaseTag != "" }

    var request: HostJobOptions.SwiftBuild? {
        if mode == .defaults { return .runnerDefault }
        let name = asset.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canBrowse, !name.isEmpty else { return nil }
        return .github(source: .init(repository: repositoryName, asset: name), tag: releaseTag)
    }
}

@MainActor @Observable
final class SwiftBuildModel: PaneSaving {
    let coordinator: CoordinatorSource

    init(coordinator: CoordinatorSource) {
        self.coordinator = coordinator
    }

    private var draft: HostSettingsDraft? { coordinator.draft }
    var selection: SwiftBuildSelection {
        get { draft?.swiftBuild ?? SwiftBuildSelection(coordinator.jobOptions) }
        set {
            draft?.swiftBuild = newValue.mode == .defaults && coordinator.jobOptions?.swiftBuild == nil ? nil : newValue
            draft?.swiftBuildError = nil
        }
    }

    var canEdit: Bool {
        coordinator.canAdminister && coordinator.managedBy == nil && coordinator.connection == nil
    }
    var showsSave: Bool { coordinator.jobOptions != nil && coordinator.canAdminister }
    var saveProgress: (completed: Int, total: Int)? { draft?.save.progress }
    var installing: Bool { draft?.save.pending.contains(.swiftBuild) == true }
    var installed: Bool? {
        switch coordinator {
        case .local(let settings): settings.swiftBuildInstalled
        case .remote(let hosts, let host): hosts.settings(of: host.id)?.report?.swiftBuildInstalled
        }
    }
    var error: String? { draft?.swiftBuildError ?? coordinator.jobOptionsReadError }
    // Choosing the same tag again lets the administrator reinstall a damaged package.
    var hasEdits: Bool { draft?.swiftBuild != nil }
    var canSave: Bool { showsSave && canEdit && !isSaving && hasEdits && selection.request != nil }

    func revert() {
        draft?.swiftBuild = nil
        draft?.swiftBuildError = nil
    }

    func save() {
        guard canSave, let draft, let request = selection.request else { return }
        draft.swiftBuildError = nil
        draft.save.start([.swiftBuild]) { [coordinator] _ in
            do {
                try await coordinator.saveJobOptions(.init(swiftBuild: request))
                draft.swiftBuild = nil
            } catch {
                draft.swiftBuildError = error.localizedDescription
            }
        }
    }
}

@MainActor
final class SwiftBuildController: NSHostingController<SwiftBuildView>, SavingPaneViewController {
    let saving: any PaneSaving

    init(model: SwiftBuildModel) {
        saving = model
        super.init(rootView: SwiftBuildView(model: model))
        sizingOptions = []
    }

    required init?(coder: NSCoder) { nil }
}

struct SwiftBuildView: View {
    @Bindable var model: SwiftBuildModel
    private struct BrowseRequest: Identifiable {
        let id = UUID()
        let selection: SwiftBuildSelection
    }

    @State private var browsing: BrowseRequest?

    var body: some View {
        if let options = model.coordinator.jobOptions {
            Form {
                Section("Current Build Service") {
                    if let release = options.swiftBuild {
                        LabeledContent("Pinned release", value: release.version)
                        if let source = options.swiftBuildSource {
                            LabeledContent("Repository", value: source.repository)
                            LabeledContent("Asset", value: source.asset)
                        }
                        if model.installed == false {
                            Label("Package missing on the coordinator. Select the asset and save again to reinstall it.",
                                  systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        }
                    } else {
                        LabeledContent("Source", value: "Runner Defaults")
                    }
                }
                .textSelection(.enabled)

                Section {
                    Picker("Source", selection: $model.selection.mode) {
                        Text("Runner Defaults").tag(SwiftBuildSelection.Mode.defaults)
                        Text("GitHub Release").tag(SwiftBuildSelection.Mode.github)
                    }
                    if model.selection.mode == .github {
                        TextField("Repository", text: $model.selection.repository, prompt: Text("owner/repository"))
                            .accessibilityIdentifier("swift-build-repository")
                        Picker("Release", selection: $model.selection.latest) {
                            Text("Latest at Save").tag(true)
                            Text("Specific Tag").tag(false)
                        }
                        if !model.selection.latest {
                            TextField("Tag", text: $model.selection.tag, prompt: Text("v1.0.0"))
                                .accessibilityIdentifier("swift-build-release")
                        }
                        HStack {
                            TextField("Asset", text: $model.selection.asset, prompt: Text("File name"))
                                .accessibilityIdentifier("swift-build-asset")
                            Button("Browse…") { browsing = BrowseRequest(selection: model.selection) }
                                .disabled(!model.selection.canBrowse)
                        }
                    }
                } header: {
                    Text("Build Service for New Jobs")
                } footer: {
                    if model.selection.mode == .github {
                        Text("Use a trusted public repository. The coordinator checks the download and pins the release for native runners and public VMs. Choose Latest at Save again to update.")
                    } else {
                        Text("Each Mac uses its own build service or the one included with Xcode.")
                    }
                }
                .disabled(!model.canEdit || model.installing)
                if model.installing {
                    ProgressView("Saving Swift Build…").controlSize(.small)
                }
                if let error = model.error { ErrorText(error) }
            }
            .formStyle(.grouped)
            .sheet(item: $browsing) { request in
                SwiftBuildAssetsSheet(repository: request.selection.repositoryName, tag: request.selection.releaseTag) { tag, name in
                    var choice = request.selection
                    choice.latest = false
                    choice.tag = tag
                    choice.asset = name
                    model.selection = choice
                }
            }
        } else if let error = model.error ?? model.coordinator.connectionFailure {
            ContentUnavailableView("Swift Build Unavailable", systemImage: "swift", description: Text(error))
        } else {
            ProgressView("Loading Swift Build…")
        }
    }
}

private struct SwiftBuildAssetsSheet: View {
    let repository: String
    let tag: String?
    let choose: (String, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var release: GitHubClient.SwiftBuildAssets?
    @State private var selected: String?
    @State private var failure: String?
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose a Release Asset").font(.title2.bold())
            Text("\(repository) · \(release?.tag ?? tag ?? "Latest")").foregroundStyle(.secondary)
            Group {
                if let failure {
                    ContentUnavailableView {
                        Label("Couldn’t Load Assets", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(failure)
                    } actions: {
                        Button("Try Again") { attempt += 1 }
                    }
                } else if let release {
                    if release.names.isEmpty {
                        ContentUnavailableView("No Eligible Assets", systemImage: "shippingbox",
                            description: Text("Choose a release with a SHA-256 checksum and an asset small enough to send to runners."))
                    } else {
                        List(release.names, id: \.self, selection: $selected) { name in
                            Label(name, systemImage: "shippingbox").lineLimit(1).truncationMode(.middle).help(name)
                        }
                        .listStyle(.bordered)
                    }
                } else { ProgressView("Loading assets…") }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Text("Choose an arm64 tar.gz package with manifest.json and SWBBuildService.bundle.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Choose") {
                    if let release, let selected { choose(release.tag, selected) }
                    dismiss()
                }
                .disabled(selected == nil)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 500, height: 360)
        .task(id: attempt) {
            failure = nil
            do {
                let result = try await GitHubClient().swiftBuildAssets(repository: repository, tag: tag)
                if !Task.isCancelled { release = result }
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}
