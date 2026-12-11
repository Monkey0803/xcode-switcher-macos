import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers
import XcodeSwitcherKit

/// The installed Xcodes and everything done to one of them.
///
/// Split out of `XcodeViewModel`, which owned every domain at once. It is the
/// largest store, and its dependencies are held to four: reporting
/// (`StatusReporting`), the configuration and its persistence
/// (`ConfigurationOwning`, one protocol rather than a closure per key), and two
/// cross-domain callbacks — the rest of the app reloads itself after a refresh or
/// a selection, and the app re-arms its directory monitors after the search
/// folders change. Nothing here reaches back into `XcodeViewModel`.
@MainActor
final class InstallationStore: ObservableObject {
    @Published private(set) var installations: [XcodeInstallation] = []
    @Published var selectedID: String?
    @Published private(set) var activeDeveloperPath: String?
    @Published private(set) var commandLineToolsPath = String(localized: "检测中…")
    @Published private(set) var isRefreshing = false
    @Published private(set) var isSwitching = false
    @Published private(set) var loadingDetailsIDs: Set<String> = []
    @Published private(set) var detailsByID: [String: XcodeDetails] = [:]
    @Published private(set) var runtimesByID: [String: [SimulatorRuntime]] = [:]
    @Published private(set) var devicesByID: [String: [SimulatorDevice]] = [:]
    /// Only needed while the creation form is open, so it is fetched then rather than on
    /// every refresh.
    @Published private(set) var deviceTypesByID: [String: [SimulatorDeviceType]] = [:]
    @Published private(set) var removingInstallationIDs: Set<String> = []

    /// Deliberately not `@Published`: only the runtime section observes it, so the
    /// download progress does not republish the whole view model.
    let runtimeOperation = RuntimeOperationState()

    /// Set by `XcodeViewModel` at construction.
    weak var status: (any StatusReporting)?
    weak var owner: (any ConfigurationOwning)?
    var didRefresh: () -> Void = {}
    var reloadSelected: (XcodeInstallation?) -> Void = { _ in }
    var searchPathsDidChange: () -> Void = {}
    var runtimeInstallationsDidChange: (XcodeInstallation) -> Void = { _ in }
    /// Told the id of a bundle that is no longer on disk, so the stores holding a
    /// measurement or a cached size for it can drop theirs too.
    var didRemoveInstallation: (String) -> Void = { _ in }
    /// System boundaries are explicit so the shipped UI tests can drive the visible
    /// failure paths without touching a developer machine: the authorization prompt
    /// and `simctl` cannot be answered inside a test.
    var activateXcode: @Sendable (XcodeInstallation) throws -> Void = { installation in
        try XcodeActivator.activate(installation)
    }
    var simulatorAction: @Sendable (String, SimulatorDevice, XcodeInstallation) -> ProcessResult = { action, device, installation in
        XcodeTooling.simulatorAction(action, device: device, installation: installation)
    }

    private var refreshTask: Task<Void, Never>?
    private var usesUITestFixture = false
    private var detailTasks: [String: Task<Void, Never>] = [:]
    private var runtimeOperationTask: Task<Void, Never>?
    /// `NSWorkspace.icon(forFile:)` goes through LaunchServices, so the result is
    /// cached instead of being re-fetched on every row render.
    private var iconCache: [String: NSImage] = [:]
    private var lastRefreshAt: Date?
    private var scannedProjectRoots: [String]?
    private var scannedProjects: [URL]?

    /// Cancelled here rather than from the model's `deinit`, which is nonisolated
    /// and so cannot call into this actor.
    deinit {
        refreshTask?.cancel()
        detailTasks.values.forEach { $0.cancel() }
        runtimeOperationTask?.cancel()
    }


    /// Supplies deterministic simulator rows for the shipped-app UI tests. Limited to
    /// the fixture mode on purpose: production still reads `simctl` rather than an
    /// in-memory shadow list.
    func setSimulatorDevicesForUITesting(_ devices: [SimulatorDevice], for installation: XcodeInstallation) {
        guard usesUITestFixture else { return }
        devicesByID[installation.id] = devices
    }

    func deleteUnavailableDevices(for installation: XcodeInstallation) {
        let unavailable = simulatorDevices(for: installation).filter { !$0.isAvailable }.count
        guard unavailable > 0 else { return }
        status?.isError = false
        status?.statusMessage = String(localized: "正在删除 \(unavailable) 个不可用 Simulator 设备…")
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                let actionResult = XcodeTooling.deleteUnavailableDevices(for: installation)
                let devices = actionResult.succeeded ? XcodeTooling.simulatorDevices(for: installation) : nil
                return (actionResult, devices)
            }.value
            guard let self else { return }
            if result.0.succeeded {
                if let devices = result.1 { devicesByID[installation.id] = devices }
                status?.isError = false
                status?.statusMessage = String(localized: "已删除 \(unavailable) 个不可用 Simulator 设备。")
            } else {
                status?.isError = true
                status?.statusMessage = String(localized: "Simulator 操作失败：\(result.0.failureDescription)")
            }
        }
    }

    /// Reloads the installed simulator runtimes the detail pane lists. The cleanup
    /// store calls this after it changes what is installed, because that list
    /// belongs to the installations rather than to the store.
    func reloadInstalledRuntimes(for installation: XcodeInstallation) {
        Task { [weak self] in
            let runtimes = await Task.detached(priority: .utility) {
                XcodeTooling.simulatorRuntimes(for: installation)
            }.value
            self?.runtimesByID[installation.id] = runtimes
        }
    }

    var selectedInstallation: XcodeInstallation? {
        installations.first { $0.id == selectedID }
    }

    var activeInstallation: XcodeInstallation? {
        installations.first { $0.developerURL.path == activeDeveloperPath }
    }

    func isActive(_ installation: XcodeInstallation) -> Bool {
        installation.developerURL.path == activeDeveloperPath
    }

    func filteredInstallations(matching filter: String) -> [XcodeInstallation] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return installations }
        return installations.filter {
            $0.name.localizedCaseInsensitiveContains(query) ||
            $0.displayVersion.localizedCaseInsensitiveContains(query) ||
            $0.appURL.path.localizedCaseInsensitiveContains(query)
        }
    }

    func refresh(silently: Bool = false) {
        // The UI suite supplies deterministic installations. Ignore every refresh
        // trigger (including status-menu callbacks) so a host Xcode cannot replace
        // that fixture while a destructive confirmation path is under test.
        guard !usesUITestFixture else { return }
        guard !isRefreshing else { return }
        scannedProjectRoots = nil
        isRefreshing = true
        if !silently { status?.statusMessage = String(localized: "正在扫描本机安装的 Xcode…") }
        let searchPaths = owner?.configuration.customSearchPaths ?? []
        refreshTask?.cancel()
        refreshTask = Task {
            let discovery = await Task.detached(priority: .userInitiated) {
                (
                    XcodeLocator.discover(searchPaths: searchPaths),
                    XcodeLocator.activeDeveloperPath(),
                    XcodeLocator.commandLineToolsPath()
                )
            }.value
            guard !Task.isCancelled else { return }
            installations = discovery.0
            activeDeveloperPath = discovery.1
            commandLineToolsPath = discovery.2
            didRefresh()
            iconCache.removeAll()
            lastRefreshAt = Date()
            if !installations.contains(where: { $0.id == selectedID }) {
                selectedID = installations.first(where: { $0.developerURL.path == activeDeveloperPath })?.id ?? installations.first?.id
            }
            isRefreshing = false
            status?.isError = installations.isEmpty
            if !silently || installations.isEmpty {
                status?.statusMessage = installations.isEmpty ? String(localized: "未发现 Xcode.app。") : String(localized: "已发现 \(installations.count) 个 Xcode。")
            }
            reloadSelected(selectedInstallation)
        }
    }

    /// Refreshes only when the installation list has gone stale. The status menu
    /// and main window call this instead of a repeating timer so the app no
    /// longer re-runs a Spotlight scan every 30 seconds while idle.
    func refreshIfStale(olderThan interval: TimeInterval = 60) {
        guard let lastRefreshAt, Date().timeIntervalSince(lastRefreshAt) < interval else {
            refresh(silently: true)
            return
        }
    }

    func icon(for installation: XcodeInstallation) -> NSImage {
        if let cached = iconCache[installation.id] { return cached }
        let image = NSWorkspace.shared.icon(forFile: installation.appURL.path)
        iconCache[installation.id] = image
        return image
    }

    func select(_ installation: XcodeInstallation) {
        selectedID = installation.id
        reloadSelected(installation)
    }

    /// Supplies deterministic data for the shipped-app UI tests without starting
    /// discovery or the per-installation background loaders.
    func replaceInstallationsForUITesting(
        _ installations: [XcodeInstallation],
        activeDeveloperPath: String?
    ) {
        usesUITestFixture = true
        self.installations = installations
        selectedID = installations.first?.id
        self.activeDeveloperPath = activeDeveloperPath
        commandLineToolsPath = activeDeveloperPath ?? String(localized: "未检测到")
    }

    var isAnyXcodeRunning: Bool {
        !XcodeProcessInspector.runningInstallations(among: installations).isEmpty
    }

    // MARK: - Removing an installed Xcode

    /// What the policy says about removing this installation right now.
    ///
    /// The detail pane calls this to disable the button and to name the reason, but
    /// the action re-runs it at the moment it executes: a disabled button is a
    /// rendering of state sampled at the last body evaluation, not a guard.
    func removalDecision(for installation: XcodeInstallation, force: Bool = false) -> XcodeRemovalDecision {
        XcodeRemoval.decide(installation, in: removalContext(for: installation, force: force))
    }

    func isRemoving(_ installation: XcodeInstallation) -> Bool {
        removingInstallationIDs.contains(installation.id)
    }

    private func removalContext(for installation: XcodeInstallation, force: Bool) -> XcodeRemovalContext {
        XcodeRemovalContext(
            knownInstallations: installations,
            activeDeveloperPath: activeDeveloperPath,
            isRunning: !XcodeProcessInspector.runningInstallations(among: [installation]).isEmpty,
            boundProjects: ProjectBindingLocator.bindings(
                to: installation,
                among: installations,
                profiles: owner?.configuration.projects ?? [],
                discoveredProjects: discoveredProjectURLs(),
                aliases: owner?.configuration.xcodeAliases ?? [:]
            ),
            force: force
        )
    }

    /// Projects found under the configured project scan directories.
    ///
    /// Cached because the answer gates a destructive action: walking the configured trees on
    /// every row render is wasteful, and walking them *asynchronously* would answer
    /// 「可以移除」 while the answer was still unknown. What makes caching safe is that the
    /// scan only matters for projects that were never added to the App — anything in the
    /// project list is read directly — and the cache is dropped on every refresh, which is
    /// the same trigger that already re-discovers installations.
    private func discoveredProjectURLs() -> [URL] {
        let roots = (owner?.configuration.projectSearchPaths ?? []).sorted()
        guard !roots.isEmpty else { return [] }
        if scannedProjectRoots == roots, let scannedProjects { return scannedProjects }
        let discovered = ProjectDirectoryScanner.scan(
            roots: roots.map { URL(fileURLWithPath: $0, isDirectory: true) }
        )
        scannedProjectRoots = roots
        scannedProjects = discovered
        return discovered
    }

    /// Moves the bundle to the Trash, drops everything that pointed at it, and rescans.
    ///
    /// To the Trash rather than deleted: this is the one action in the app that
    /// removes something Xcode cannot rebuild, so it has to stay recoverable — which
    /// is exactly the difference between it and the cache cleanup next to it.
    func remove(_ installation: XcodeInstallation) {
        guard !removingInstallationIDs.contains(installation.id) else { return }
        // Re-decided here rather than trusted from the view: the machine can change
        // between the body that disabled the button and the click that ran it.
        let context = removalContext(for: installation, force: false)
        if case let .refused(refusal) = XcodeRemoval.decide(installation, in: context) {
            status?.isError = true
            status?.statusMessage = refusal.message
            return
        }
        removingInstallationIDs.insert(installation.id)
        // One label rather than two interpolations: `String(localized:)` keys on the
        // sentence, and this one reads the same in both languages.
        let label = "\(installation.name) \(installation.displayVersion)"
        status?.isError = false
        status?.statusMessage = String(localized: "正在把 \(label) 移到废纸篓…")
        AppLog.logger(.cleanup).notice(
            "removing \(installation.appURL.path, privacy: .public) (\(installation.displayVersion, privacy: .public))"
        )
        Task { [weak self] in
            let outcome = await Task.detached(priority: .utility) { () -> XcodeRemovalResult in
                do {
                    switch try XcodeRemoval.remove(installation, in: context) {
                    case .trashed(let url): return .trashed(url)
                    case .alreadyGone: return .alreadyGone
                    }
                } catch {
                    return .failed(error.localizedDescription)
                }
            }.value
            guard let self else { return }
            removingInstallationIDs.remove(installation.id)
            completeRemoval(outcome, of: installation)
        }
    }

    /// A `Sendable` result rather than `Result<_, Error>`: the failure crosses back
    /// from the detached task, and `any Error` does not.
    private enum XcodeRemovalResult: Sendable {
        case trashed(URL)
        case alreadyGone
        case failed(String)
    }

    private func completeRemoval(_ outcome: XcodeRemovalResult, of installation: XcodeInstallation) {
        let cleanupLog = AppLog.logger(.cleanup)
        let label = "\(installation.name) \(installation.displayVersion)"
        switch outcome {
        case .failed(let message):
            cleanupLog.error(
                "removal failed for \(installation.appURL.path, privacy: .public): \(message, privacy: .public)"
            )
            status?.isError = true
            status?.statusMessage = String(localized: "移除失败：\(message)")
        case .alreadyGone:
            // Not a failure: a stale list row is the usual reason something looked
            // removable, and the same case is treated as information for runtimes.
            cleanupLog.notice("already gone: \(installation.appURL.path, privacy: .public)")
            forget(installation)
            status?.isError = false
            // The same sentence the runtime cleanup uses for this case; the key
            // already exists and both mean "it was not there after all".
            status?.statusMessage = String(localized: "\(label) 已经不存在，列表已刷新。")
        case .trashed(let url):
            cleanupLog.notice(
                "trashed \(installation.appURL.path, privacy: .public) to \(url.path, privacy: .public)"
            )
            forget(installation)
            status?.isError = false
            status?.statusMessage = String(localized: "已把 \(label) 移到废纸篓，需要时可以恢复。")
        }
        refresh(silently: true)
    }

    /// Drops every trace of a bundle that is gone: the persisted references, and the
    /// per-installation caches that would otherwise let the UI draw a version that is
    /// no longer there.
    private func forget(_ installation: XcodeInstallation) {
        let id = installation.id
        // Dropped from the list here rather than left to the rescan that follows: that
        // rescan is asynchronous, and under the UI-test fixture it deliberately never
        // runs at all, so the row would otherwise sit there advertising a bundle that
        // is in the Trash.
        installations.removeAll { $0.id == id }
        owner?.configuration.forgetInstallation(id: id)
        owner?.persist()
        detailsByID.removeValue(forKey: id)
        runtimesByID.removeValue(forKey: id)
        devicesByID.removeValue(forKey: id)
        deviceTypesByID.removeValue(forKey: id)
        iconCache.removeValue(forKey: id)
        if selectedID == id { selectedID = nil }
        didRemoveInstallation(id)
    }


    /// The Xcode app icon, taken from a locally installed copy.
    ///
    /// Deliberately read from the user's own installation rather than shipped in the
    /// bundle: the icon is Apple's artwork, and this app has always shown it by asking
    /// the local bundle (the installed list and the detail header both do). Nil when no
    /// Xcode is installed at all, where the version list falls back to a symbol.
    var xcodeIcon: NSImage? {
        installations.first.map { icon(for: $0) }
    }


    func loadDetails(for installation: XcodeInstallation) {
        // The UI fixture supplies every visible detail itself. A background `simctl`
        // read here would overwrite those rows with whatever happens to be installed
        // on the machine running the test.
        guard !usesUITestFixture else { return }
        guard detailsByID[installation.id] == nil, detailTasks[installation.id] == nil else { return }
        loadingDetailsIDs.insert(installation.id)
        detailTasks[installation.id] = Task.detached(priority: .utility) { [weak self] in
            let result = (
                XcodeTooling.details(for: installation),
                XcodeTooling.simulatorRuntimes(for: installation),
                XcodeTooling.simulatorDevices(for: installation)
            )
            guard !Task.isCancelled else {
                await self?.completeDetailsLoad(for: installation.id, result: nil)
                return
            }
            await self?.completeDetailsLoad(for: installation.id, result: result)
        }
    }

    func isLoadingDetails(for installation: XcodeInstallation) -> Bool {
        loadingDetailsIDs.contains(installation.id)
    }

    private func completeDetailsLoad(for id: String, result: (XcodeDetails, [SimulatorRuntime], [SimulatorDevice])?) {
        if let result {
            detailsByID[id] = result.0
            runtimesByID[id] = result.1
            devicesByID[id] = result.2
        }
        loadingDetailsIDs.remove(id)
        detailTasks[id] = nil
    }

    /// A description of the running Xcodes, or nil when a switch needs no confirmation.
    private static func runningXcodeDescription(among installations: [XcodeInstallation]) -> String? {
        let running = XcodeProcessInspector.runningInstallations(among: installations)
        guard !running.isEmpty else { return nil }
        return running.map { "\($0.name) \($0.displayVersion)" }.joined(separator: "、")
    }

    private static func confirmSwitchWhileXcodeRuns(_ running: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "Xcode 正在运行")
        alert.informativeText = String(localized: "\(running) 正在运行。切换会改变它正在使用的工具链，可能影响正在进行的构建或调试。")
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "仍要切换"))
        alert.addButton(withTitle: String(localized: "取消"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    func activateSelection() {
        guard let installation = selectedInstallation else { return }
        activate(installation)
    }

    /// Switches the active developer directory.
    ///
    /// A running Xcode keeps using the toolchain it was started with, so this asks
    /// first. The confirmation lives here rather than in a view because both the
    /// menu bar and the settings window come through this method, and the settings
    /// window already prompts modally elsewhere.
    func activate(_ installation: XcodeInstallation, thenOpen project: URL? = nil, force: Bool = false) {
        if installation.developerURL.path == activeDeveloperPath {
            status?.statusMessage = String(localized: "所选 Xcode 已处于激活状态。")
            if let project { XcodeActions.open(project, with: installation) }
            return
        }
        guard !isSwitching else { return }
        if !force, let running = Self.runningXcodeDescription(among: installations) {
            guard Self.confirmSwitchWhileXcodeRuns(running) else {
                status?.statusMessage = String(localized: "已取消切换。")
                return
            }
        }
        if let activeInstallation {
            recordActivation(activeInstallation)
        }
        isSwitching = true
        status?.isError = false
        status?.statusMessage = String(localized: "正在请求管理员授权…")
        let switchLog = AppLog.logger(.switching)
        // Captured before the detached task: the closure is @Sendable and cannot read
        // main-actor state.
        let activateXcode = activateXcode
        switchLog.info("switch requested: \(installation.developerURL.path, privacy: .public) (was \(self.activeDeveloperPath ?? "none", privacy: .public))")
        Task {
            let errorMessage = await Task.detached(priority: .userInitiated) { () -> String? in
                do {
                    try activateXcode(installation)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            isSwitching = false
            if let errorMessage {
                status?.isError = true
                status?.statusMessage = String(localized: "切换失败：\(errorMessage)")
                switchLog.error("switch failed: \(errorMessage, privacy: .public)")
                return
            }
            activeDeveloperPath = XcodeLocator.activeDeveloperPath()
            let verified = activeDeveloperPath == installation.developerURL.path
            status?.isError = !verified
            status?.statusMessage = verified ? String(localized: "已激活并验证 Xcode \(installation.displayVersion)。") : String(localized: "切换命令完成，但未能验证当前开发者目录。")
            if verified {
                switchLog.notice("switch verified: \(installation.developerURL.path, privacy: .public)")
                recordActivation(installation)
            } else {
                switchLog.error("switch not verified: xcode-select reports \(self.activeDeveloperPath ?? "none", privacy: .public), expected \(installation.developerURL.path, privacy: .public)")
            }
            if let project, verified { XcodeActions.open(project, with: installation) }
        }
    }

    func openSelectedXcode() {
        guard let selectedInstallation, XcodeActions.openXcode(selectedInstallation) else {
            status?.statusMessage = String(localized: "无法打开所选 Xcode。")
            status?.isError = true
            return
        }
        status?.statusMessage = String(localized: "已打开 Xcode \(selectedInstallation.displayVersion)。")
        status?.isError = false
    }

    func openTerminal(for installation: XcodeInstallation, directory: URL? = nil) {
        let target = directory ?? FileManager.default.homeDirectoryForCurrentUser
        let success = XcodeActions.openTerminal(at: target, developerPath: installation.developerURL.path)
        status?.isError = !success
        status?.statusMessage = success ? String(localized: "已打开终端，DEVELOPER_DIR 指向 Xcode \(installation.displayVersion)。") : String(localized: "无法打开终端。")
    }

    /// The shell assignment that makes one session use this Xcode without
    /// changing the system-wide developer directory, and therefore without
    /// administrator authorization.
    nonisolated static func developerDirectoryExport(for installation: XcodeInstallation) -> String {
        ProjectEnvironmentOutput.exportDeveloperDirectory(installation.developerURL.path).shellSource
    }

    func copyDeveloperDirectoryExport(for installation: XcodeInstallation) {
        NSPasteboard.general.replaceContents(with: Self.developerDirectoryExport(for: installation))
        status?.statusMessage = String(localized: "已复制 export 命令。粘贴到终端即可让该会话使用 Xcode \(installation.displayVersion)，不会修改系统设置。")
        status?.isError = false
    }

    func toggleFavorite(_ installation: XcodeInstallation) {
        if owner?.configuration.favoriteIDs.contains(installation.id) == true {
            owner?.configuration.favoriteIDs.remove(installation.id)
        } else {
            owner?.configuration.favoriteIDs.insert(installation.id)
        }
        owner?.persist()
    }

    func isFavorite(_ installation: XcodeInstallation) -> Bool {
        owner?.configuration.favoriteIDs.contains(installation.id) == true
    }

    func alias(for installation: XcodeInstallation) -> String {
        owner?.configuration.xcodeAliases[installation.id] ?? ""
    }

    func updateAlias(for installation: XcodeInstallation, value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            owner?.configuration.xcodeAliases.removeValue(forKey: installation.id)
        } else {
            owner?.configuration.xcodeAliases[installation.id] = trimmed
        }
        owner?.persist()
    }




    func addSearchPath() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            for url in panel.urls where !(owner?.configuration.customSearchPaths.contains(url.path) ?? false) {
                owner?.configuration.customSearchPaths.append(url.path)
            }
            owner?.persist()
            refresh()
            searchPathsDidChange()
        }
    }

    func removeSearchPath(_ path: String) {
        owner?.configuration.customSearchPaths.removeAll { $0 == path }
        owner?.persist()
        refresh()
        searchPathsDidChange()
    }

    /// Whether this installation already has an available runtime for `platform`.
    ///
    /// For iOS the installed runtime is additionally checked against the iPhoneOS SDK
    /// version, as before. For the other platforms the SDK version of the *iOS* platform
    /// says nothing about them, so "any available runtime of this platform" is the
    /// honest answer.
    func hasAvailableRuntime(for installation: XcodeInstallation, platform: SimulatorPlatform = .iOS) -> Bool {
        guard let runtimes = runtimesByID[installation.id] else { return false }
        let matching = runtimes.filter { $0.isAvailable && platform.owns(runtimeIdentifier: $0.id) }
        guard platform == .iOS,
              let sdkVersion = detailsByID[installation.id]?.sdkVersion,
              !sdkVersion.isEmpty,
              sdkVersion != XcodeDetails.unknownValue else {
            return !matching.isEmpty
        }
        return matching.contains { $0.version == sdkVersion }
    }

    func downloadRuntime(platform: SimulatorPlatform = .iOS) {
        guard let installation = selectedInstallation, !runtimeOperation.isBusy else { return }
        if hasAvailableRuntime(for: installation, platform: platform) {
            status?.statusMessage = String(localized: "当前 Xcode 已有可用的 \(platform.displayName) Simulator Runtime。")
            status?.isError = false
            return
        }
        runtimeOperation.begin(.download, message: String(localized: "正在准备下载…"))
        status?.statusMessage = String(localized: "正在下载 \(platform.displayName) Simulator Runtime…")
        AppLog.logger(.runtime).info(
            "\(platform.rawValue, privacy: .public) runtime download requested for \(installation.id, privacy: .public)"
        )
        runtimeOperationTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let result = XcodeTooling.downloadRuntime(for: platform, installation: installation) { output in
                let message = output.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !message.isEmpty else { return }
                Task { @MainActor in self.runtimeOperation.update(message) }
            }
            let runtimes = result.succeeded ? XcodeTooling.simulatorRuntimes(for: installation) : nil
            await self.completeRuntimeDownload(result: result, runtimes: runtimes, installationID: installation.id, platform: platform)
        }
    }

    func cancelRuntimeDownload() {
        cancelRuntimeOperation()
    }

    func cancelRuntimeOperation() {
        guard runtimeOperation.isBusy else { return }
        runtimeOperation.update(String(localized: "正在取消…"))
        runtimeOperationTask?.cancel()
    }

    func exportRuntime(
        _ runtime: SimulatorRuntime,
        format: RuntimeExportFormat,
        installation: XcodeInstallation
    ) {
        guard !runtimeOperation.isBusy else { return }
        guard runtime.isAvailable, runtime.platform != nil else {
            status?.isError = true
            status?.statusMessage = XcodeTooling.RuntimeTransferError.unsupportedPlatform.localizedDescription
            return
        }

        let baseName = [runtime.platform?.displayName, runtime.version, runtime.build]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        switch format {
        case .nativeBundle:
            panel.allowedContentTypes = [UTType(filenameExtension: "exportedBundle") ?? .bundle]
            panel.nameFieldStringValue = "\(baseName).exportedBundle"
        case .zip:
            panel.allowedContentTypes = [.zip]
            panel.nameFieldStringValue = "\(baseName).zip"
            panel.message = String(localized: "创建 ZIP 时会同时保留 Runtime 安装包和压缩文件，请确保目标磁盘至少有两个 Runtime 大小的可用空间。")
        }
        guard panel.runModal() == .OK, let requestedDestination = panel.url else { return }

        let staging = requestedDestination.deletingLastPathComponent()
            .appendingPathComponent(".xcode-switcher-runtime-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        } catch {
            status?.isError = true
            status?.statusMessage = String(localized: "无法创建导出目录：\(error.localizedDescription)")
            return
        }

        runtimeOperation.begin(.export, message: String(localized: "正在导出 \(runtime.name)（\(runtime.build)）…"))
        status?.isError = false
        status?.statusMessage = String(localized: "正在导出 Simulator Runtime…")
        runtimeOperationTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            defer { try? FileManager.default.removeItem(at: staging) }
            let exportResult = XcodeTooling.exportRuntime(
                runtime,
                installation: installation,
                destination: staging,
                progress: { output in self.publishRuntimeProgress(output) }
            )
            guard exportResult.succeeded else {
                await self.completeRuntimeTransfer(
                    result: exportResult,
                    successMessage: "",
                    successURL: nil
                )
                return
            }
            do {
                let package = try XcodeTooling.singleRuntimePackage(in: staging)
                try XcodeTooling.validateExportedRuntime(at: package, matches: runtime)
                let finalURL: URL
                switch format {
                case .nativeBundle:
                    let actualExtension = package.pathExtension
                    finalURL = requestedDestination.pathExtension.caseInsensitiveCompare(actualExtension) == .orderedSame
                        ? requestedDestination
                        : requestedDestination.deletingPathExtension().appendingPathExtension(actualExtension)
                case .zip:
                    finalURL = requestedDestination
                    await self.runtimeOperation.change(to: .archive, message: String(localized: "正在打包 ZIP…"))
                }
                let result = try XcodeTooling.finalizeRuntimeExport(
                    packageURL: package,
                    destination: finalURL,
                    format: format,
                    replaceExisting: finalURL == requestedDestination,
                    progress: { output in self.publishRuntimeProgress(output) }
                )
                await self.completeRuntimeTransfer(
                    result: result,
                    successMessage: String(localized: "Runtime 已导出。"),
                    successURL: finalURL
                )
            } catch {
                await self.completeRuntimeTransfer(error: error)
            }
        }
    }

    static func makeRuntimeImportPanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [
            .zip,
            UTType(filenameExtension: "dmg") ?? .diskImage,
            UTType(filenameExtension: "exportedBundle") ?? .bundle,
            .folder
        ]
        return panel
    }

    func importRuntime(for installation: XcodeInstallation) {
        guard !runtimeOperation.isBusy else { return }
        let panel = Self.makeRuntimeImportPanel()
        guard panel.runModal() == .OK, let sourceURL = panel.url else { return }
        let ext = sourceURL.pathExtension.lowercased()
        do {
            try XcodeTooling.validateRuntimeImportPackage(at: sourceURL)
        } catch {
            status?.isError = true
            status?.statusMessage = error.localizedDescription
            return
        }

        runtimeOperation.begin(.importRuntime, message: String(localized: "正在准备导入…"))
        status?.isError = false
        status?.statusMessage = String(localized: "正在导入 Simulator Runtime…")
        runtimeOperationTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            var temporaryDirectory: URL?
            defer {
                if let temporaryDirectory { try? FileManager.default.removeItem(at: temporaryDirectory) }
            }
            do {
                let packageURL: URL
                if ext == "zip" {
                    try XcodeTooling.validateZipArchiveEntries(at: sourceURL)
                    let directory = FileManager.default.temporaryDirectory
                        .appendingPathComponent("XcodeSwitcherRuntimeImport-\(UUID().uuidString)", isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                    temporaryDirectory = directory
                    await self.runtimeOperation.change(to: .extract, message: String(localized: "正在解压 Runtime…"))
                    let extraction = XcodeTooling.extractRuntimeArchive(
                        archiveURL: sourceURL,
                        destination: directory,
                        progress: { output in self.publishRuntimeProgress(output) }
                    )
                    guard extraction.succeeded else {
                        await self.completeRuntimeTransfer(result: extraction, successMessage: "", successURL: nil)
                        return
                    }
                    packageURL = try XcodeTooling.validateExtractedArchive(at: directory)
                    try XcodeTooling.validateRuntimeImportPackage(at: packageURL)
                } else {
                    packageURL = sourceURL
                }

                let requiresAdministratorPrivileges = packageURL.pathExtension
                    .localizedCaseInsensitiveCompare("exportedBundle") == .orderedSame
                let installMessage = requiresAdministratorPrivileges
                    ? String(localized: "正在请求管理员授权以安装 Runtime…")
                    : String(localized: "正在安装 Runtime…")
                await self.runtimeOperation.change(to: .importRuntime, message: installMessage)
                let result = XcodeTooling.importRuntime(
                    packageURL: packageURL,
                    installation: installation,
                    requiresAdministratorPrivileges: requiresAdministratorPrivileges,
                    progress: { output in self.publishRuntimeProgress(output) }
                )
                guard result.succeeded else {
                    await self.completeRuntimeTransfer(result: result, successMessage: "", successURL: nil)
                    return
                }
                let runtimes = XcodeTooling.simulatorRuntimes(for: installation)
                await self.completeRuntimeImport(runtimes: runtimes, installation: installation)
            } catch {
                await self.completeRuntimeTransfer(error: error)
            }
        }
    }

    nonisolated private func publishRuntimeProgress(_ output: String) {
        let message = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return }
        Task { @MainActor [weak self] in self?.runtimeOperation.update(message) }
    }

    func simulatorDevices(for installation: XcodeInstallation) -> [SimulatorDevice] {
        devicesByID[installation.id] ?? []
    }

    /// Runs one `simctl` mutation and reloads the device list when it worked.
    ///
    /// The messages are passed in whole rather than assembled from a verb: injecting
    /// 「克隆」 into a shared template (「正在%@ Simulator %@…」) cannot be translated,
    /// because English needs a progressive form ("Cloning…") that the imperative button
    /// label ("Clone") cannot supply.
    private func mutateSimulatorDevices(
        start: String,
        success: String,
        installation: XcodeInstallation,
        operation: @escaping @Sendable () -> ProcessResult
    ) {
        status?.statusMessage = start
        status?.isError = false
        Task { @MainActor in
            let outcome = await Task.detached(priority: .utility) {
                let result = operation()
                let devices = result.succeeded ? XcodeTooling.simulatorDevices(for: installation) : nil
                return (result, devices)
            }.value
            if outcome.0.succeeded {
                if let devices = outcome.1 { devicesByID[installation.id] = devices }
                status?.statusMessage = success
            } else {
                status?.isError = true
                status?.statusMessage = String(localized: "Simulator 操作失败：\(outcome.0.failureDescription)")
            }
        }
    }

    func performSimulatorAction(_ action: String, device: SimulatorDevice, installation: XcodeInstallation) {
        guard ["boot", "shutdown", "erase", "delete"].contains(action) else { return }
        // A `switch` expression may only be the source of an assignment, so it is bound
        // to a local before being passed on.
        let start = switch action {
        case "boot":
            String(localized: "正在启动 Simulator \(device.name)…")
        case "shutdown":
            String(localized: "正在关闭 Simulator \(device.name)…")
        case "delete":
            String(localized: "正在删除 Simulator \(device.name)…")
        default:
            String(localized: "正在抹掉 Simulator \(device.name)…")
        }
        let simulatorAction = simulatorAction
        mutateSimulatorDevices(
            start: start,
            success: String(localized: "Simulator \(device.name) 操作完成。"),
            installation: installation
        ) {
            simulatorAction(action, device, installation)
        }
    }

    /// A copy of an existing device. It gets its own UDID, so the original is untouched.
    func cloneSimulatorDevice(_ device: SimulatorDevice, newName: String, installation: XcodeInstallation) {
        mutateSimulatorDevices(
            start: String(localized: "正在克隆 Simulator \(device.name)…"),
            success: String(localized: "已克隆为 \(newName)。"),
            installation: installation
        ) {
            XcodeTooling.cloneSimulatorDevice(device, newName: newName, installation: installation)
        }
    }

    func renameSimulatorDevice(_ device: SimulatorDevice, newName: String, installation: XcodeInstallation) {
        mutateSimulatorDevices(
            start: String(localized: "正在重命名 Simulator \(device.name)…"),
            success: String(localized: "已重命名为 \(newName)。"),
            installation: installation
        ) {
            XcodeTooling.renameSimulatorDevice(device, newName: newName, installation: installation)
        }
    }

    func createSimulatorDevice(
        name: String,
        deviceType: SimulatorDeviceType,
        runtime: SimulatorRuntime,
        installation: XcodeInstallation
    ) {
        mutateSimulatorDevices(
            start: String(localized: "正在创建 Simulator \(name)…"),
            success: String(localized: "已创建 Simulator \(name)。"),
            installation: installation
        ) {
            XcodeTooling.createSimulatorDevice(
                name: name,
                deviceTypeID: deviceType.id,
                runtimeID: runtime.id,
                installation: installation
            )
        }
    }

    /// Device types are only needed while the creation form is open.
    func loadSimulatorDeviceTypes(for installation: XcodeInstallation) {
        guard deviceTypesByID[installation.id] == nil else { return }
        Task { @MainActor in
            let types = await Task.detached(priority: .utility) {
                XcodeTooling.simulatorDeviceTypes(for: installation)
            }.value
            deviceTypesByID[installation.id] = types
        }
    }

    func simulatorDeviceTypes(for installation: XcodeInstallation) -> [SimulatorDeviceType] {
        deviceTypesByID[installation.id] ?? []
    }

    func rollbackToPreviousXcode() {
        let candidates = (owner?.configuration.activationHistory ?? []).compactMap { id in
            installations.first { $0.id == id }
        }
        guard let previous = candidates.first(where: { !isActive($0) }) else {
            status?.statusMessage = String(localized: "没有可回滚的上一个 Xcode。")
            status?.isError = true
            return
        }
        activate(previous)
    }

    private func recordActivation(_ installation: XcodeInstallation) {
        owner?.configuration.activationHistory.removeAll { $0 == installation.id }
        owner?.configuration.activationHistory.insert(installation.id, at: 0)
        owner?.configuration.activationHistory = Array((owner?.configuration.activationHistory ?? []).prefix(10))
        owner?.persist()
    }

    private func completeRuntimeDownload(
        result: ProcessResult,
        runtimes: [SimulatorRuntime]?,
        installationID: String,
        platform: SimulatorPlatform
    ) {
        runtimeOperationTask = nil
        status?.isError = !result.succeeded && !result.cancelled
        let downloadLog = AppLog.logger(.runtime)
        if result.succeeded {
            downloadLog.notice("\(platform.rawValue, privacy: .public) runtime download finished for \(installationID, privacy: .public)")
            status?.statusMessage = String(localized: "\(platform.displayName) Simulator Runtime 下载命令已完成。")
            runtimeOperation.finish(String(localized: "下载完成"))
        } else if result.cancelled {
            downloadLog.notice("\(platform.rawValue, privacy: .public) runtime download cancelled for \(installationID, privacy: .public)")
            status?.statusMessage = String(localized: "已取消 \(platform.displayName) Simulator Runtime 下载。")
            runtimeOperation.finish(String(localized: "已取消"))
        } else {
            downloadLog.error("\(platform.rawValue, privacy: .public) runtime download failed for \(installationID, privacy: .public): \(result.failureDescription, privacy: .public)")
            status?.statusMessage = String(localized: "下载失败：\(result.failureDescription)")
            runtimeOperation.finish(result.failureDescription)
        }
        if let runtimes {
            runtimesByID[installationID] = runtimes
            if let installation = installations.first(where: { $0.id == installationID }) {
                runtimeInstallationsDidChange(installation)
            }
        }
    }

    private func completeRuntimeTransfer(
        result: ProcessResult,
        successMessage: String,
        successURL: URL?
    ) {
        runtimeOperationTask = nil
        if result.succeeded {
            status?.isError = false
            status?.statusMessage = successMessage
            runtimeOperation.finish(successMessage)
            if let successURL { NSWorkspace.shared.activateFileViewerSelecting([successURL]) }
        } else if result.cancelled {
            status?.isError = false
            status?.statusMessage = String(localized: "已取消 Runtime 操作。")
            runtimeOperation.finish(String(localized: "已取消"))
        } else {
            status?.isError = true
            status?.statusMessage = String(localized: "Runtime 操作失败：\(result.failureDescription)")
            runtimeOperation.finish(result.failureDescription)
        }
    }

    private func completeRuntimeTransfer(error: Error) {
        runtimeOperationTask = nil
        status?.isError = true
        status?.statusMessage = String(localized: "Runtime 操作失败：\(error.localizedDescription)")
        runtimeOperation.finish(error.localizedDescription)
    }

    private func completeRuntimeImport(
        runtimes: [SimulatorRuntime],
        installation: XcodeInstallation
    ) {
        runtimeOperationTask = nil
        runtimesByID[installation.id] = runtimes
        runtimeInstallationsDidChange(installation)
        status?.isError = false
        status?.statusMessage = String(localized: "Simulator Runtime 导入完成。")
        runtimeOperation.finish(String(localized: "导入完成"))
    }

    func openXcodeSettings(for installation: XcodeInstallation) {
        status?.statusMessage = String(localized: "已打开 \(installation.name)，正在显示 Xcode Settings…")
        status?.isError = false
        // The menu automation runs a second later and can fail (missing
        // Accessibility permission, unexpected menu layout), so the result is
        // reported instead of leaving the user guessing.
        XcodeActions.openXcodeSettings(for: installation) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success:
                    self.status?.statusMessage = String(localized: "已在 \(installation.name) 中打开 Settings。")
                    self.status?.isError = false
                case let .failure(error):
                    self.status?.statusMessage = error.errorDescription ?? String(localized: "无法打开 Xcode Settings。")
                    self.status?.isError = true
                }
            }
        }
    }

    /// Turns a stored value into what the UI shows. The "unknown" sentinel is
    /// stored untranslated (logic compares it) and localized only here.
    private static func displayValue(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return String(localized: "检测中…") }
        return raw == XcodeDetails.unknownValue ? String(localized: "未知") : raw
    }

    func diagnostics(for installation: XcodeInstallation) -> [XcodeDiagnostic] {
        let details = detailsByID[installation.id]
        return [
            XcodeDiagnostic(title: String(localized: "应用路径"), value: installation.appURL.path, isWarning: false),
            XcodeDiagnostic(title: String(localized: "Developer 路径"), value: installation.developerURL.path, isWarning: false),
            XcodeDiagnostic(title: String(localized: "当前激活"), value: installation.developerURL.path == activeDeveloperPath ? String(localized: "是") : String(localized: "否"), isWarning: installation.developerURL.path != activeDeveloperPath),
            XcodeDiagnostic(title: String(localized: "iPhoneOS SDK"), value: Self.displayValue(details?.sdkVersion), isWarning: false),
            XcodeDiagnostic(title: String(localized: "Swift"), value: details?.swiftVersion ?? String(localized: "检测中…"), isWarning: false),
            XcodeDiagnostic(title: String(localized: "xcode-select 当前路径"), value: commandLineToolsPath, isWarning: false)
        ]
    }
}
