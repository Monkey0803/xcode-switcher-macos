import AppKit
import ApplicationServices
import Carbon
import Darwin
import Foundation
import Security

public struct ProcessResult: Sendable {
    let status: Int32
    public let stdout: String
    let stderr: String
    let timedOut: Bool
    public let cancelled: Bool
    public var succeeded: Bool { status == 0 && !timedOut && !cancelled }

    public init(status: Int32, stdout: String, stderr: String, timedOut: Bool = false, cancelled: Bool = false) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
        self.cancelled = cancelled
    }

    public var failureDescription: String {
        if cancelled { return String(localized: "操作已取消。") }
        if timedOut { return String(localized: "操作超时。") }
        if !stderr.isEmpty { return stderr }
        return String(localized: "命令执行失败（退出码 \(status)）。")
    }
}

/// One captured standard-output or standard-error stream.
///
/// Reads are non-blocking and driven by `poll`, so a child that hands its pipe
/// to a surviving grandchild (for example `xcodebuild -downloadPlatform`) can
/// never block the caller on a pipe that will not reach EOF.
private struct ProcessOutputStream {
    let fileDescriptor: Int32
    private let handle: FileHandle
    private var captured = Data()
    private(set) var isOpen = true

    init(_ handle: FileHandle) {
        self.handle = handle
        self.fileDescriptor = handle.fileDescriptor
        let flags = fcntl(fileDescriptor, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fileDescriptor, F_SETFL, flags | O_NONBLOCK)
        }
    }

    var text: String { String(data: captured, encoding: .utf8) ?? "" }

    /// Drains everything currently buffered and returns the number of bytes read.
    @discardableResult
    mutating func drain(progress: (@Sendable (String) -> Void)?) -> Int {
        guard isOpen else { return 0 }
        var total = 0
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(fileDescriptor, bytes.baseAddress, bytes.count)
            }
            if count > 0 {
                let data = Data(buffer[0..<count])
                captured.append(data)
                total += count
                if let progress, let chunk = String(data: data, encoding: .utf8), !chunk.isEmpty {
                    progress(chunk)
                }
                continue
            }
            if count == 0 {
                close()
                return total
            }
            if errno == EINTR { continue }
            // EAGAIN only means the pipe is momentarily empty; every other
            // failure means the descriptor is no longer usable.
            if errno != EAGAIN && errno != EWOULDBLOCK { close() }
            return total
        }
    }

    mutating func close() {
        guard isOpen else { return }
        isOpen = false
        try? handle.close()
    }
}

public enum ProcessRunner {
    /// Time allowed to collect output the child already wrote after it exits.
    private static let outputDrainGrace: TimeInterval = 0.3
    /// Time allowed for a process to exit after `SIGTERM` before `SIGKILL`.
    private static let terminationGrace: TimeInterval = 1.0
    private static let pollIntervalMilliseconds: Int32 = 50

    public static func run(
        executable: String,
        arguments: [String],
        environment: [String: String] = [:],
        currentDirectory: URL? = nil,
        timeout: TimeInterval? = 60,
        progress: (@Sendable (String) -> Void)? = nil
    ) -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var mergedEnvironment = ProcessInfo.processInfo.environment
        environment.forEach { mergedEnvironment[$0.key] = $0.value }
        process.environment = mergedEnvironment
        process.currentDirectoryURL = currentDirectory

        let standardOutput = Pipe()
        let standardError = Pipe()
        process.standardOutput = standardOutput
        process.standardError = standardError

        let startedAt = Date()
        do {
            try process.run()
        } catch {
            return ProcessResult(status: -1, stdout: "", stderr: error.localizedDescription)
        }

        // The parent must release its own write ends, otherwise the read ends
        // never observe EOF after the child exits.
        standardOutput.fileHandleForWriting.closeFile()
        standardError.fileHandleForWriting.closeFile()

        var streams = [
            ProcessOutputStream(standardOutput.fileHandleForReading),
            ProcessOutputStream(standardError.fileHandleForReading)
        ]

        let deadline = timeout.map { startedAt.addingTimeInterval($0) }
        var timedOut = false
        var cancelled = false
        var lastActivity = startedAt

        while true {
            let now = Date()
            if Task.isCancelled {
                cancelled = true
                break
            }
            if let deadline, now >= deadline {
                timedOut = true
                break
            }
            if !process.isRunning {
                let streamsClosed = !streams.contains { $0.isOpen }
                // A surviving grandchild can keep a pipe open forever; stop once
                // the direct child is gone and its remaining output has drained.
                if streamsClosed || now.timeIntervalSince(lastActivity) >= outputDrainGrace {
                    break
                }
            }
            if drain(&streams, progress: progress) > 0 {
                lastActivity = Date()
            }
        }

        if cancelled || timedOut {
            terminate(process)
        }
        process.waitUntilExit()

        return ProcessResult(
            status: process.terminationStatus,
            stdout: streams[0].text.trimmingCharacters(in: .whitespacesAndNewlines),
            stderr: streams[1].text.trimmingCharacters(in: .whitespacesAndNewlines),
            timedOut: timedOut,
            cancelled: cancelled
        )
    }

    /// Waits for readable output and drains it. Returns the number of bytes read.
    @discardableResult
    private static func drain(
        _ streams: inout [ProcessOutputStream],
        progress: (@Sendable (String) -> Void)?
    ) -> Int {
        var descriptors: [pollfd] = []
        var streamIndices: [Int] = []
        for (index, stream) in streams.enumerated() where stream.isOpen {
            descriptors.append(pollfd(fd: stream.fileDescriptor, events: Int16(POLLIN), revents: 0))
            streamIndices.append(index)
        }

        guard !descriptors.isEmpty else {
            // Nothing left to read: stay responsive to cancellation and to the
            // child exiting instead of spinning on an empty descriptor set.
            Thread.sleep(forTimeInterval: TimeInterval(pollIntervalMilliseconds) / 1000)
            return 0
        }

        guard poll(&descriptors, nfds_t(descriptors.count), pollIntervalMilliseconds) > 0 else {
            return 0
        }

        var total = 0
        for (position, descriptor) in descriptors.enumerated() {
            let events = Int32(descriptor.revents)
            guard events & POLLIN != 0 || events & POLLHUP != 0 || events & POLLERR != 0 else { continue }
            total += streams[streamIndices[position]].drain(progress: progress)
        }
        return total
    }

    /// Ends the process, escalating to `SIGKILL` so the caller can never block
    /// on a child that ignores `SIGTERM`.
    private static func terminate(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        let deadline = Date().addingTimeInterval(terminationGrace)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard process.isRunning else { return }
        kill(process.processIdentifier, SIGKILL)
        process.waitUntilExit()
    }

    static func output(executable: String, arguments: [String], environment: [String: String] = [:]) -> String? {
        let result = run(executable: executable, arguments: arguments, environment: environment)
        return result.succeeded && !result.stdout.isEmpty ? result.stdout : nil
    }
}

public enum XcodeLocator {
    private static let bundleIdentifier = "com.apple.dt.Xcode"

    public static func discover(searchPaths: [String]) -> [XcodeInstallation] {
        var candidates = Set<URL>()

        if let spotlightResults = ProcessRunner.output(
            executable: "/usr/bin/mdfind",
            arguments: ["kMDItemCFBundleIdentifier == '\(bundleIdentifier)'"]
        ) {
            spotlightResults.split(whereSeparator: \.isNewline).forEach {
                candidates.insert(URL(fileURLWithPath: String($0)).resolvingSymlinksInPath())
            }
        }

        let fileManager = FileManager.default
        let standardFolders = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        ]
        for folder in standardFolders {
            addApplications(in: folder, to: &candidates)
        }

        for path in searchPaths where !path.isEmpty {
            addApplicationsRecursively(in: URL(fileURLWithPath: path), to: &candidates)
        }

        return candidates.compactMap(installation(at:)).sorted { lhs, rhs in
            let versionComparison = lhs.version.compare(rhs.version, options: .numeric)
            if versionComparison != .orderedSame {
                return versionComparison == .orderedDescending
            }
            return lhs.appURL.path.localizedStandardCompare(rhs.appURL.path) == .orderedAscending
        }
    }

    public static func activeDeveloperPath() -> String? {
        let result = ProcessRunner.run(executable: "/usr/bin/xcode-select", arguments: ["-p"])
        guard result.succeeded else { return nil }
        return URL(fileURLWithPath: result.stdout).resolvingSymlinksInPath().path
    }

    public static func commandLineToolsPath() -> String {
        activeDeveloperPath() ?? String(localized: "未配置")
    }

    private static func addApplications(in folder: URL, to candidates: inout Set<URL>) {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        candidates.formUnion(contents.filter { $0.pathExtension == "app" }.map { $0.resolvingSymlinksInPath() })
    }

    private static func addApplicationsRecursively(in folder: URL, to candidates: inout Set<URL>) {
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        if folder.pathExtension == "app" {
            candidates.insert(folder.resolvingSymlinksInPath())
            return
        }
        guard let enumerator = FileManager.default.enumerator(
            at: folder,
            includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return }
        for case let url as URL in enumerator where url.pathExtension == "app" {
            candidates.insert(url.resolvingSymlinksInPath())
        }
    }

    private static func installation(at appURL: URL) -> XcodeInstallation? {
        let resolvedURL = appURL.resolvingSymlinksInPath()
        let infoURL = resolvedURL.appendingPathComponent("Contents/Info.plist")
        guard let info = NSDictionary(contentsOf: infoURL) as? [String: Any],
              info["CFBundleIdentifier"] as? String == bundleIdentifier,
              let version = info["CFBundleShortVersionString"] as? String,
              FileManager.default.fileExists(atPath: resolvedURL.appendingPathComponent("Contents/Developer").path) else {
            return nil
        }
        return XcodeInstallation(
            appURL: resolvedURL,
            version: version,
            build: XcodeBundleMetadata.publicBuild(appURL: resolvedURL)
                ?? (info["CFBundleVersion"] as? String ?? "")
        )
    }
}

/// Apple's public build string for an installed Xcode.
///
/// `Contents/version.plist` is authoritative and agrees with `xcodebuild -version`.
/// The two build-shaped numbers in `Info.plist` are **not** it — for Xcode 26.3,
/// `DTXcodeBuild` is `17C528` (the RC 2 build) and `CFBundleVersion` is `24587`,
/// while the released build is `17C529`. Showing either in the UI would label a
/// shipped Xcode with a build Apple never published for it, and matching release
/// notes on it would pick the wrong entry.
public enum XcodeBundleMetadata {
    public static func publicBuild(appURL: URL) -> String? {
        let versionURL = appURL.appendingPathComponent("Contents/version.plist")
        guard let version = NSDictionary(contentsOf: versionURL) as? [String: Any],
              let build = version["ProductBuildVersion"] as? String,
              !build.isEmpty else { return nil }
        return build
    }
}

public enum XcodeTooling {
    public static func details(for installation: XcodeInstallation) -> XcodeDetails {
        let environment = ["DEVELOPER_DIR": installation.developerURL.path]
        let sdkResult = ProcessRunner.run(
            executable: "/usr/bin/xcrun",
            arguments: ["--sdk", "iphoneos", "--show-sdk-version"],
            environment: environment,
            timeout: 20
        )
        let sdk = sdkResult.succeeded && !sdkResult.stdout.isEmpty ? sdkResult.stdout : XcodeDetails.unknownValue
        let swiftResult = ProcessRunner.run(
            executable: "/usr/bin/xcrun",
            arguments: ["swift", "--version"],
            environment: environment,
            timeout: 20
        )
        let swift = swiftResult.stdout
            .split(separator: "\n")
            .first(where: { $0.lowercased().contains("swift version") })
            .map(String.init) ?? String(localized: "未检测到")
        return XcodeDetails(swiftVersion: swift, sdkVersion: sdk, isCommandLineTools: false)
    }

    public static func simulatorRuntimes(for installation: XcodeInstallation) -> [SimulatorRuntime] {
        let result = ProcessRunner.run(
            executable: "/usr/bin/xcrun",
            arguments: ["simctl", "list", "runtimes", "--json"],
            environment: ["DEVELOPER_DIR": installation.developerURL.path],
            timeout: 30
        )
        guard result.succeeded, let data = result.stdout.data(using: .utf8) else { return [] }
        return parseSimulatorRuntimes(data: data)
    }

    static func parseSimulatorRuntimes(data: Data) -> [SimulatorRuntime] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let runtimes = root["runtimes"] as? [[String: Any]] else { return [] }
        var seenIdentifiers = Set<String>()
        return runtimes.compactMap { runtime in
            guard let identifier = runtime["identifier"] as? String,
                  seenIdentifiers.insert(identifier).inserted,
                  let name = runtime["name"] as? String else { return nil }
            let version = runtime["version"] as? String ?? "未知"  // unlocalized-audit:ok：哨兵值，写进被比较的模型字段
            let available = runtime["isAvailable"] as? Bool ?? (runtime["availability"] as? String)?.contains("available") ?? false
            return SimulatorRuntime(
                id: identifier,
                name: name,
                version: version,
                build: runtime["buildversion"] as? String ?? "",
                platform: (runtime["platform"] as? String).flatMap(SimulatorPlatform.init(rawValue:)),
                supportedArchitectures: runtime["supportedArchitectures"] as? [String] ?? [],
                isAvailable: available,
                supportedDeviceTypes: runtime["supportedDeviceTypes"] as? [String] ?? []
            )
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public static func simulatorDevices(for installation: XcodeInstallation) -> [SimulatorDevice] {
        let result = ProcessRunner.run(
            executable: "/usr/bin/xcrun",
            arguments: ["simctl", "list", "devices", "--json"],
            environment: ["DEVELOPER_DIR": installation.developerURL.path],
            timeout: 30
        )
        guard result.succeeded, let data = result.stdout.data(using: .utf8) else { return [] }
        return parseSimulatorDevices(data: data)
    }

    static func parseSimulatorDevices(data: Data) -> [SimulatorDevice] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let deviceGroups = root["devices"] as? [String: [[String: Any]]] else { return [] }
        return deviceGroups.flatMap { runtimeID, devices in
            devices.compactMap { device in
                guard let id = device["udid"] as? String,
                      let name = device["name"] as? String else { return nil }
                let state = device["state"] as? String ?? "未知"  // unlocalized-audit:ok：同上，simctl 字段缺失时的哨兵
                let available = device["isAvailable"] as? Bool ?? true
                return SimulatorDevice(id: id, name: name, state: state, runtimeID: runtimeID, isAvailable: available)
            }
        }.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// Runs one `simctl` subcommand against the given Xcode's own toolchain. Every
    /// device mutation goes through here, so the `DEVELOPER_DIR` handling and the
    /// timeout are stated once.
    private static func simctl(
        _ arguments: [String],
        installation: XcodeInstallation,
        timeout: TimeInterval = 120
    ) -> ProcessResult {
        ProcessRunner.run(
            executable: "/usr/bin/xcrun",
            arguments: ["simctl"] + arguments,
            environment: ["DEVELOPER_DIR": installation.developerURL.path],
            timeout: timeout
        )
    }

    /// The device types the given Xcode's `simctl` can create.
    public static func simulatorDeviceTypes(for installation: XcodeInstallation) -> [SimulatorDeviceType] {
        let result = simctl(["list", "devicetypes", "--json"], installation: installation, timeout: 30)
        guard result.succeeded, let data = result.stdout.data(using: .utf8) else { return [] }
        return parseSimulatorDeviceTypes(data: data)
    }

    static func parseSimulatorDeviceTypes(data: Data) -> [SimulatorDeviceType] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let types = root["devicetypes"] as? [[String: Any]] else { return [] }
        var seenIdentifiers = Set<String>()
        return types.compactMap { type in
            guard let identifier = type["identifier"] as? String,
                  seenIdentifiers.insert(identifier).inserted,
                  let name = type["name"] as? String else { return nil }
            return SimulatorDeviceType(
                id: identifier,
                name: name,
                productFamily: type["productFamily"] as? String ?? ""
            )
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    @discardableResult
    public static func simulatorAction(
        _ action: String,
        device: SimulatorDevice,
        installation: XcodeInstallation
    ) -> ProcessResult {
        simctl([action, device.id], installation: installation)
    }

    /// A brand-new device of the given type on the given runtime.
    @discardableResult
    public static func createSimulatorDevice(
        name: String,
        deviceTypeID: String,
        runtimeID: String,
        installation: XcodeInstallation
    ) -> ProcessResult {
        simctl(["create", name, deviceTypeID, runtimeID], installation: installation)
    }

    /// A copy of an existing device, with its own name and UDID.
    @discardableResult
    public static func cloneSimulatorDevice(
        _ device: SimulatorDevice,
        newName: String,
        installation: XcodeInstallation
    ) -> ProcessResult {
        simctl(["clone", device.id, newName], installation: installation)
    }

    @discardableResult
    public static func renameSimulatorDevice(
        _ device: SimulatorDevice,
        newName: String,
        installation: XcodeInstallation
    ) -> ProcessResult {
        simctl(["rename", device.id, newName], installation: installation)
    }

    /// Devices not supported by the current Xcode SDK. They cannot be booted or
    /// erased, so nothing in the UI can act on them one by one and they accumulate
    /// until `simctl delete unavailable` removes them.
    public static func deleteUnavailableDevices(for installation: XcodeInstallation) -> ProcessResult {
        ProcessRunner.run(
            executable: "/usr/bin/xcrun",
            arguments: ["simctl", "delete", "unavailable"],
            environment: ["DEVELOPER_DIR": installation.developerURL.path],
            timeout: 300
        )
    }

    /// Lists installed runtime images with the given Xcode's own `simctl`, so the
    /// listing and the deletions below resolve against the same developer directory.
    public static func simulatorRuntimeSizes(
        for installation: XcodeInstallation
    ) -> [DiskUsageReporter.SimulatorRuntime] {
        guard let json = simulatorRuntimeListJSON(for: installation) else { return [] }
        return DiskUsageReporter.parseSimulatorRuntimes(json)
    }

    /// The identifiers `simctl` currently reports, or nil when the listing itself
    /// failed.
    ///
    /// The two must be told apart before deleting: "the listing failed" is not "the
    /// image is gone", and treating them alike would silently skip real deletions.
    /// The raw keys are used rather than `parseSimulatorRuntimes`, which drops entries
    /// it cannot display (no bundle path or no size) — an entry that is merely
    /// unlistable is still something `simctl` can delete.
    static func currentRuntimeIdentifiers(for installation: XcodeInstallation) -> Set<String>? {
        guard let json = simulatorRuntimeListJSON(for: installation) else { return nil }
        guard let data = json.data(using: .utf8),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]]
        else { return nil }
        var identifiers = Set(entries.keys)
        for entry in entries.values {
            if let identifier = entry["identifier"] as? String { identifiers.insert(identifier) }
        }
        return identifiers
    }

    /// Raw output of `simctl runtime list -j`, or nil when the call failed.
    static func simulatorRuntimeListJSON(for installation: XcodeInstallation) -> String? {
        let result = ProcessRunner.run(
            executable: "/usr/bin/xcrun",
            arguments: ["simctl", "runtime", "list", "-j"],
            environment: ["DEVELOPER_DIR": installation.developerURL.path],
            timeout: 120
        )
        guard result.succeeded else { return nil }
        return result.stdout
    }

    /// Deletes one runtime image by the UUID `simctl runtime list -j` reports.
    static func deleteSimulatorRuntime(
        _ identifier: String,
        installation: XcodeInstallation
    ) -> ProcessResult {
        ProcessRunner.run(
            executable: "/usr/bin/xcrun",
            arguments: ["simctl", "runtime", "delete", identifier],
            environment: ["DEVELOPER_DIR": installation.developerURL.path],
            timeout: 600
        )
    }

    /// Deletes several runtime images, one call each.
    ///
    /// The loop is a hard requirement rather than a convenience: `simctl runtime
    /// delete` accepts exactly one identifier per invocation, and passing two
    /// silently ignores the second (verified with `--dry-run`). That is why a
    /// selector-based delete removed a single image per invocation, leaving the user
    /// to click 清理 once per runtime.
    ///
    /// Three outcomes, because they are three different things to tell the user:
    ///
    /// - `succeeded`: gone.
    /// - `alreadyGone`: the identifier no longer resolves. A row goes stale whenever
    ///   the image is removed or replaced by Xcode or another tool while the app is
    ///   open, and deleting it then makes `simctl` exit 2 with "No matching images
    ///   found to delete" — an outcome, not a failure. The current list is re-read
    ///   first so the doomed call is not even made, and the marker is checked again
    ///   per identifier because a delete can still race with another tool.
    /// - `failures`: anything else, with `simctl`'s own message. Returning the
    ///   identifier alone is what made the UI report a bare runtime name —
    ///   「清理失败：iOS 27.0 (24A5380i)」 — with nothing to explain it.
    public static func deleteSimulatorRuntimes(
        _ identifiers: [String],
        installation: XcodeInstallation
    ) -> (succeeded: [String], alreadyGone: [String], failures: [(identifier: String, reason: String)]) {
        // nil means the listing failed; then nothing is assumed gone and every
        // identifier is attempted as before.
        let known = currentRuntimeIdentifiers(for: installation)
        var succeeded: [String] = []
        var alreadyGone: [String] = []
        var failures: [(identifier: String, reason: String)] = []
        for identifier in identifiers {
            if let known, !known.contains(identifier) {
                alreadyGone.append(identifier)
                continue
            }
            let result = deleteSimulatorRuntime(identifier, installation: installation)
            if result.succeeded {
                succeeded.append(identifier)
            } else if SimulatorRuntimeReclaim.matchedNothing(result) {
                alreadyGone.append(identifier)
            } else {
                failures.append((identifier, deletionReason(result)))
            }
        }
        return (succeeded, alreadyGone, failures)
    }

    /// `simctl`'s own message for a failed delete, flattened onto one line.
    ///
    /// A status bar has one line, and simctl's version of this failure is two
    /// ("No runtime disk images or bundles found matching '…'. Try 'runtime list'."
    /// followed by "No matching images found to delete"), so the newlines become
    /// spaces rather than being truncated away.
    static func deletionReason(_ result: ProcessResult) -> String {
        result.failureDescription
            .split(whereSeparator: \.isNewline)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
    }

    /// Bulk reclaim. With `dryRun` this is simctl's own preview, so the user is shown
    /// exactly what simctl would remove rather than a locally derived guess.
    public static func reclaimSimulatorRuntimes(
        _ reclaim: SimulatorRuntimeReclaim,
        installation: XcodeInstallation,
        dryRun: Bool
    ) -> ProcessResult {
        var arguments = ["simctl", "runtime", "delete"] + reclaim.selectorArguments
        if dryRun { arguments.append("--dry-run") }
        return ProcessRunner.run(
            executable: "/usr/bin/xcrun",
            arguments: arguments,
            environment: ["DEVELOPER_DIR": installation.developerURL.path],
            timeout: 1_800
        )
    }

    /// Downloads the Simulator runtime for one platform.
    ///
    /// `-downloadPlatform` takes exactly `iOS|watchOS|tvOS|visionOS`; each is a separate
    /// multi-gigabyte download, so this stays one platform per call and the UI picks.
    public static func downloadRuntime(
        for platform: SimulatorPlatform,
        installation: XcodeInstallation,
        progress: (@Sendable (String) -> Void)? = nil
    ) -> ProcessResult {
        return ProcessRunner.run(
            executable: "/usr/bin/xcodebuild",
            arguments: ["-downloadPlatform", platform.rawValue],
            environment: ["DEVELOPER_DIR": installation.developerURL.path],
            timeout: 7_200,
            progress: progress
        )
    }

    public struct ExportedRuntimeMetadata: Equatable, Sendable {
        public let version: String
        public let build: String
        public let architectures: [String]
    }

    public enum RuntimeTransferError: LocalizedError {
        case unsupportedPlatform
        case missingExportedPackage
        case multipleExportedPackages
        case invalidExportedMetadata
        case exportedRuntimeMismatch(expected: String, actual: String)
        case unsupportedImportPackage
        case unsafeArchive

        public var errorDescription: String? {
            switch self {
            case .unsupportedPlatform:
                String(localized: "无法识别这个 Runtime 的平台，不能导出。")
            case .missingExportedPackage:
                String(localized: "导出完成，但没有找到生成的 Runtime 安装包。")
            case .multipleExportedPackages:
                String(localized: "目录中包含多个 Runtime 安装包，无法确定要使用哪一个。")
            case .invalidExportedMetadata:
                String(localized: "Runtime 安装包的元数据无效。")
            case let .exportedRuntimeMismatch(expected, actual):
                String(localized: "导出的 Runtime 与所选版本不一致：期望 \(expected)，实际为 \(actual)。")
            case .unsupportedImportPackage:
                String(localized: "请选择 .dmg、.exportedBundle 或本应用导出的 .zip 文件。")
            case .unsafeArchive:
                String(localized: "ZIP 中包含不安全的路径或符号链接，已停止导入。")
            }
        }
    }

    public static func runtimeExportArguments(runtime: SimulatorRuntime, destination: URL) -> [String] {
        guard let platform = runtime.platform else { return [] }
        return [
            "-downloadPlatform", platform.rawValue,
            "-exportPath", destination.path,
            "-buildVersion", runtime.version
        ]
    }

    public static func runtimeImportArguments(packageURL: URL) -> [String] {
        ["-importPlatform", packageURL.path]
    }

    public static func exportRuntime(
        _ runtime: SimulatorRuntime,
        installation: XcodeInstallation,
        destination: URL,
        progress: (@Sendable (String) -> Void)? = nil
    ) -> ProcessResult {
        let arguments = runtimeExportArguments(runtime: runtime, destination: destination)
        guard !arguments.isEmpty else {
            return ProcessResult(
                status: -1,
                stdout: "",
                stderr: RuntimeTransferError.unsupportedPlatform.localizedDescription
            )
        }
        return ProcessRunner.run(
            executable: "/usr/bin/xcodebuild",
            arguments: arguments,
            environment: ["DEVELOPER_DIR": installation.developerURL.path],
            timeout: 7_200,
            progress: progress
        )
    }

    public static func importRuntime(
        packageURL: URL,
        installation: XcodeInstallation,
        requiresAdministratorPrivileges: Bool = false,
        progress: (@Sendable (String) -> Void)? = nil
    ) -> ProcessResult {
        if requiresAdministratorPrivileges {
            return ProcessRunner.run(
                executable: "/usr/bin/osascript",
                arguments: ["-e", runtimeAdministratorImportScript(
                    packageURL: packageURL,
                    installation: installation
                )],
                timeout: 7_200,
                progress: progress
            )
        }
        return ProcessRunner.run(
            executable: "/usr/bin/xcodebuild",
            arguments: runtimeImportArguments(packageURL: packageURL),
            environment: ["DEVELOPER_DIR": installation.developerURL.path],
            timeout: 7_200,
            progress: progress
        )
    }

    public static func runtimeAdministratorImportScript(
        packageURL: URL,
        installation: XcodeInstallation
    ) -> String {
        let command = runtimeAdministratorImportCommand(
            packageURL: packageURL,
            installation: installation
        )
        return "do shell script \(XcodeActivator.appleScriptQuote(command)) with administrator privileges"
    }

    public static func runtimeAdministratorImportCommand(
        packageURL: URL,
        installation: XcodeInstallation
    ) -> String {
        [
            "/usr/bin/env",
            "DEVELOPER_DIR=\(installation.developerURL.path)",
            "/usr/bin/xcodebuild",
            "-importPlatform",
            packageURL.path
        ].map(EnvironmentDoctor.shellQuoted).joined(separator: " ")
    }

    /// Prepare the complete output before publishing it. Staging and destination
    /// must share a volume: renamex_np atomically exchanges even nonempty bundles,
    /// and leaves the existing destination untouched if publication fails.
    public static func finalizeRuntimeExport(
        packageURL: URL,
        destination: URL,
        format: RuntimeExportFormat,
        replaceExisting: Bool,
        progress: (@Sendable (String) -> Void)? = nil,
        archive: (@Sendable (URL, URL) -> ProcessResult)? = nil
    ) throws -> ProcessResult {
        func cancelledResult() -> ProcessResult {
            ProcessResult(status: -1, stdout: "", stderr: "", cancelled: true)
        }
        guard !Task.isCancelled else { return cancelledResult() }
        var temporaryArchive: URL?
        defer {
            if let temporaryArchive { try? FileManager.default.removeItem(at: temporaryArchive) }
        }
        let preparedURL: URL
        switch format {
        case .nativeBundle:
            preparedURL = packageURL
        case .zip:
            preparedURL = packageURL.deletingLastPathComponent()
                .appendingPathComponent("\(UUID().uuidString).zip")
            temporaryArchive = preparedURL
            let result = archive?(packageURL, preparedURL) ?? archiveRuntime(
                packageURL: packageURL, destination: preparedURL, progress: progress
            )
            guard result.succeeded else { return result }
        }
        guard !Task.isCancelled else { return cancelledResult() }
        let exists = FileManager.default.fileExists(atPath: destination.path)
        guard !exists || replaceExisting else { throw CocoaError(.fileWriteFileExists) }
        // EXCL prevents replacing a destination that appeared after the check.
        // SWAP preserves the original until the new output has taken its place.
        let flags = UInt32(exists ? RENAME_SWAP : RENAME_EXCL)
        guard renamex_np(preparedURL.path, destination.path, flags) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        if exists { try? FileManager.default.removeItem(at: preparedURL) }
        return ProcessResult(status: 0, stdout: "", stderr: "")
    }

    /// The native export is an ordinary directory on some Macs, not a registered
    /// file package. Validate its contents rather than relying on its UTType.
    public static func validateRuntimeImportPackage(at packageURL: URL) throws {
        let values = try packageURL.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
        switch packageURL.pathExtension.lowercased() {
        case "exportedbundle":
            guard values.isDirectory == true else { throw RuntimeTransferError.unsupportedImportPackage }
            _ = try exportedRuntimeMetadata(at: packageURL)
        case "zip", "dmg":
            guard values.isRegularFile == true else { throw RuntimeTransferError.unsupportedImportPackage }
        default:
            throw RuntimeTransferError.unsupportedImportPackage
        }
    }

    public static func archiveRuntime(
        packageURL: URL,
        destination: URL,
        progress: (@Sendable (String) -> Void)? = nil
    ) -> ProcessResult {
        ProcessRunner.run(
            executable: "/usr/bin/ditto",
            arguments: ["-c", "-k", "--sequesterRsrc", "--keepParent", packageURL.path, destination.path],
            timeout: 7_200,
            progress: progress
        )
    }

    public static func extractRuntimeArchive(
        archiveURL: URL,
        destination: URL,
        progress: (@Sendable (String) -> Void)? = nil
    ) -> ProcessResult {
        ProcessRunner.run(
            executable: "/usr/bin/ditto",
            arguments: ["-x", "-k", archiveURL.path, destination.path],
            timeout: 7_200,
            progress: progress
        )
    }

    public static func validateZipArchiveEntries(at archiveURL: URL) throws {
        let listing = ProcessRunner.run(
            executable: "/usr/bin/unzip",
            arguments: ["-Z1", archiveURL.path],
            timeout: 60
        )
        guard listing.succeeded else {
            throw RuntimeTransferError.unsupportedImportPackage
        }
        guard zipEntryPathsAreSafe(listing.stdout) else {
            throw RuntimeTransferError.unsafeArchive
        }
        let attributes = ProcessRunner.run(
            executable: "/usr/bin/zipinfo",
            arguments: ["-l", archiveURL.path],
            timeout: 60
        )
        guard attributes.succeeded else {
            throw RuntimeTransferError.unsupportedImportPackage
        }
        guard zipEntryTypesAreSafe(attributes.stdout) else {
            throw RuntimeTransferError.unsafeArchive
        }
    }

    public static func zipEntryPathsAreSafe(_ listing: String) -> Bool {
        for rawEntry in listing.split(whereSeparator: \.isNewline) {
            let entry = rawEntry.replacingOccurrences(of: "\\", with: "/")
            let components = entry.split(separator: "/", omittingEmptySubsequences: false)
            if entry.hasPrefix("/") || components.contains("..") {
                return false
            }
        }
        return true
    }

    public static func zipEntryTypesAreSafe(_ listing: String) -> Bool {
        !listing.split(whereSeparator: \.isNewline).contains { $0.first == "l" }
    }

    public static func exportedRuntimeMetadata(at packageURL: URL) throws -> ExportedRuntimeMetadata {
        let metadataURL = packageURL.appendingPathComponent("ExportedMetadata.plist")
        guard let data = try? Data(contentsOf: metadataURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let properties = plist["MobileAssetProperties"] as? [String: Any],
              let version = properties["SimulatorVersion"] as? String,
              let build = properties["Build"] as? String else {
            throw RuntimeTransferError.invalidExportedMetadata
        }
        return ExportedRuntimeMetadata(
            version: version,
            build: build,
            architectures: properties["Architectures"] as? [String] ?? []
        )
    }

    public static func validateExportedRuntime(at packageURL: URL, matches runtime: SimulatorRuntime) throws {
        guard packageURL.pathExtension.localizedCaseInsensitiveCompare("exportedBundle") == .orderedSame else {
            return
        }
        let metadata = try exportedRuntimeMetadata(at: packageURL)
        let expected = [runtime.version, runtime.build].filter { !$0.isEmpty }.joined(separator: " (") + (runtime.build.isEmpty ? "" : ")")
        let actual = "\(metadata.version) (\(metadata.build))"
        guard metadata.version == runtime.version,
              runtime.build.isEmpty || metadata.build == runtime.build else {
            throw RuntimeTransferError.exportedRuntimeMismatch(expected: expected, actual: actual)
        }
    }

    public static func runtimePackages(in directory: URL) throws -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var packages: [URL] = []
        for case let url as URL in enumerator {
            let ext = url.pathExtension.lowercased()
            if ext == "exportedbundle" || ext == "dmg" {
                packages.append(url)
                if ext == "exportedbundle" { enumerator.skipDescendants() }
            }
        }
        return packages
    }

    public static func singleRuntimePackage(in directory: URL) throws -> URL {
        let packages = try runtimePackages(in: directory)
        guard !packages.isEmpty else { throw RuntimeTransferError.missingExportedPackage }
        guard packages.count == 1 else { throw RuntimeTransferError.multipleExportedPackages }
        return packages[0]
    }

    public static func validateExtractedArchive(at directory: URL) throws -> URL {
        let root = directory.standardizedFileURL.path + "/"
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: []
        ) else { throw RuntimeTransferError.missingExportedPackage }
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey])
            if values.isSymbolicLink == true || !url.standardizedFileURL.path.hasPrefix(root) {
                throw RuntimeTransferError.unsafeArchive
            }
        }
        return try singleRuntimePackage(in: directory)
    }
}

private final class XcodeAuthorizationSession: @unchecked Sendable {
    private let lock = NSLock()
    private var authorization: AuthorizationRef?

    deinit {
        if let authorization {
            AuthorizationFree(authorization, [.destroyRights])
        }
    }

    func execute(toolPath: String, arguments: [String]) throws {
        try lock.withLock {
            var authorization = try authorizationReference()
            var rightsStatus = copyExecuteRights(for: toolPath, authorization: authorization)
            if rightsStatus == errAuthorizationInvalidRef {
                resetAuthorization()
                authorization = try authorizationReference()
                rightsStatus = copyExecuteRights(for: toolPath, authorization: authorization)
            }
            guard rightsStatus == errAuthorizationSuccess else {
                throw authorizationError(rightsStatus, action: String(localized: "获取管理员授权"))
            }

            let executeStatus = executeWithPrivileges(
                authorization: authorization,
                toolPath: toolPath,
                arguments: arguments
            )
            guard executeStatus == errAuthorizationSuccess else {
                if executeStatus == errAuthorizationInvalidRef {
                    resetAuthorization()
                }
                throw authorizationError(executeStatus, action: String(localized: "执行 Xcode 切换"))
            }
        }
    }

    private func authorizationReference() throws -> AuthorizationRef {
        if let authorization { return authorization }
        var authorization: AuthorizationRef?
        let status = AuthorizationCreate(nil, nil, [], &authorization)
        guard status == errAuthorizationSuccess, let authorization else {
            throw authorizationError(status, action: String(localized: "创建授权会话"))
        }
        self.authorization = authorization
        return authorization
    }

    private func copyExecuteRights(for toolPath: String, authorization: AuthorizationRef) -> OSStatus {
        kAuthorizationRightExecute.withCString { rightName in
            toolPath.withCString { toolPathPointer in
                var item = AuthorizationItem(
                    name: rightName,
                    valueLength: toolPath.utf8.count,
                    value: UnsafeMutableRawPointer(mutating: toolPathPointer),
                    flags: 0
                )
                return withUnsafeMutablePointer(to: &item) { itemPointer in
                    var rights = AuthorizationRights(count: 1, items: itemPointer)
                    return AuthorizationCopyRights(
                        authorization,
                        &rights,
                        nil,
                        [.interactionAllowed, .extendRights],
                        nil
                    )
                }
            }
        }
    }

    private func resetAuthorization() {
        if let authorization {
            AuthorizationFree(authorization, [.destroyRights])
        }
        authorization = nil
    }

    private func authorizationError(_ status: OSStatus, action: String) -> NSError {
        NSError(
            domain: "XcodeSwitcher.Authorization",
            code: Int(status),
            userInfo: [NSLocalizedDescriptionKey: String(localized: "\(action)失败（错误码 \(status)）。")]
        )
    }

    private func executeWithPrivileges(
        authorization: AuthorizationRef,
        toolPath: String,
        arguments: [String]
    ) -> OSStatus {
        let argumentPointers = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: arguments.count + 1)
        argumentPointers.initialize(repeating: nil, count: arguments.count + 1)
        defer {
            for index in arguments.indices {
                if let pointer = argumentPointers[index] {
                    free(pointer)
                }
            }
            argumentPointers.deinitialize(count: arguments.count + 1)
            argumentPointers.deallocate()
        }

        for (index, argument) in arguments.enumerated() {
            argumentPointers[index] = strdup(argument)
        }

        var communicationsPipe: UnsafeMutablePointer<FILE>?
        let status = toolPath.withCString { toolPathPointer in
            argumentPointers.withMemoryRebound(
                to: UnsafeMutablePointer<CChar>.self,
                capacity: arguments.count + 1
            ) { pointer in
                xcodeAuthorizationExecuteWithPrivileges(
                    authorization,
                    toolPathPointer,
                    [],
                    UnsafePointer(pointer),
                    &communicationsPipe
                )
            }
        }
        guard status == errAuthorizationSuccess else { return status }

        // Reading to EOF waits for xcode-select to finish before returning.
        if let communicationsPipe {
            var buffer = [UInt8](repeating: 0, count: 4096)
            while buffer.withUnsafeMutableBytes({ bytes in
                fread(bytes.baseAddress, 1, bytes.count, communicationsPipe)
            }) > 0 {}
            fclose(communicationsPipe)
        }
        return status
    }
}

// Decision (2026-09-11, final): this deprecated symbol stays. `xcode-select
// --switch` needs root, and the supported replacement is a privileged helper
// registered with `SMAppService.daemon(plistName:)` — but Apple requires every
// app containing a LaunchDaemon to be code signed and notarized ("Apps that
// contain LaunchDaemons must be notarized", SMAppService.h), while this project
// keeps shipping ad-hoc signed direct-distribution builds. The maintainer
// decided the migration is not worth that cost, so no privileged helper will be
// added. The root-free `DEVELOPER_DIR` route stays available in the UI for
// anyone who would rather not authorize a system-wide switch.
//
// Swift marks this legacy symbol unavailable. Keep the compatibility
// declaration local so the authorization session can reuse its token on
// supported macOS versions without persisting credentials.
@_silgen_name("AuthorizationExecuteWithPrivileges")
private func xcodeAuthorizationExecuteWithPrivileges(
    _ authorization: AuthorizationRef,
    _ pathToTool: UnsafePointer<CChar>,
    _ options: AuthorizationFlags,
    _ arguments: UnsafePointer<UnsafeMutablePointer<CChar>>,
    _ communicationsPipe: UnsafeMutablePointer<UnsafeMutablePointer<FILE>?>?
) -> OSStatus

/// Xcodes that are running right now.
///
/// Apple gives every Xcode — stable, beta and renamed copies — the same bundle
/// identifier `com.apple.dt.Xcode`, so the bundle URL is what tells them apart.
/// `xcode-select --switch` changes the toolchain underneath a running Xcode, which
/// can disturb an ongoing build or debug session, so the app and the CLI ask first.
public enum XcodeProcessInspector {
    static func runningAppURLs(
        applications: [NSRunningApplication] = NSWorkspace.shared.runningApplications
    ) -> [URL] {
        applications
            .filter { $0.bundleIdentifier == "com.apple.dt.Xcode" }
            .compactMap { $0.bundleURL?.standardizedFileURL }
    }

    /// Pure matching step, so it can be covered without a running Xcode.
    static func runningInstallations(
        among installations: [XcodeInstallation],
        runningAppURLs: [URL]
    ) -> [XcodeInstallation] {
        let running = Set(runningAppURLs.map(\.path))
        return installations.filter { running.contains($0.appURL.standardizedFileURL.path) }
    }

    public static func runningInstallations(among installations: [XcodeInstallation]) -> [XcodeInstallation] {
        runningInstallations(among: installations, runningAppURLs: runningAppURLs())
    }
}

public enum XcodeActivator {
    private static let authorizationSession = XcodeAuthorizationSession()

    public static func activate(_ installation: XcodeInstallation) throws {
        try authorizationSession.execute(
            toolPath: "/usr/bin/xcode-select",
            arguments: ["--switch", installation.developerURL.path]
        )
    }

    static func appleScriptQuote(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
        return "\"\(escaped)\""
    }
}

public enum XcodeActions {
    public static func open(_ project: URL, with installation: XcodeInstallation) {
        NSWorkspace.shared.open(
            [project],
            withApplicationAt: installation.appURL,
            configuration: NSWorkspace.OpenConfiguration(),
            completionHandler: nil
        )
    }

    public static func openXcode(_ installation: XcodeInstallation) -> Bool {
        NSWorkspace.shared.open(installation.appURL)
    }

    public static func openTerminal(at directory: URL, developerPath: String) -> Bool {
        let terminalURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        guard FileManager.default.fileExists(atPath: terminalURL.path) else { return false }

        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("XcodeSwitcher-\(UUID().uuidString)")
            .appendingPathExtension("command")
        let command = """
        #!/bin/zsh
        export DEVELOPER_DIR=\(shellQuote(developerPath))
        cd \(shellQuote(directory.path)) || exit 1
        clear
        exec /bin/zsh -l
        """
        do {
            try command.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
            let result = ProcessRunner.run(
                executable: "/usr/bin/open",
                arguments: ["-a", terminalURL.path, scriptURL.path]
            )
            if result.succeeded {
                DispatchQueue.main.asyncAfter(deadline: .now() + 60) {
                    try? FileManager.default.removeItem(at: scriptURL)
                }
            } else {
                try? FileManager.default.removeItem(at: scriptURL)
            }
            return result.succeeded
        } catch {
            try? FileManager.default.removeItem(at: scriptURL)
            return false
        }
    }

    public static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Xcode exposes no public URL scheme for its Settings window, so this drives
    /// its menu bar through System Events. That needs Accessibility permission and
    /// depends on the menu layout, so the outcome is reported instead of assumed.
    public static func openXcodeSettings(
        for installation: XcodeInstallation,
        completion: @escaping @Sendable (Result<Void, XcodeSettingsError>) -> Void
    ) {
        guard NSWorkspace.shared.open(installation.appURL) else {
            completion(.failure(.cannotLaunch))
            return
        }
        guard AXIsProcessTrusted() else {
            completion(.failure(.accessibilityPermissionMissing))
            return
        }
        let processName = installation.name
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            completion(performXcodeSettingsScript(processName: processName))
        }
    }

    /// Kept separate from the runner so the script syntax can be compiled and
    /// validated in tests without ever executing it.
    static func xcodeSettingsScript(processName: String) -> String {
        // unlocalized-audit:ok：脚本里的中文是匹配菜单栏用的令牌（Xcode 界面语言是中文时），不是文案
        """
        tell application "System Events"
            tell process \(XcodeActivator.appleScriptQuote(processName))
                set appMenuBarItem to menu bar item 2 of menu bar 1
                click appMenuBarItem
                set didClickSettings to false
                tell menu 1 of appMenuBarItem
                    repeat with menuItem in menu items
                        set itemTitle to title of menuItem
                        if itemTitle contains "Settings" or itemTitle contains "设置" then
                            click menuItem
                            set didClickSettings to true
                            exit repeat
                        end if
                    end repeat
                end tell
                if didClickSettings then
                    return "ok"
                else
                    return "missing-settings-item"
                end if
            end tell
        end tell
        """
    }

    private static func performXcodeSettingsScript(processName: String) -> Result<Void, XcodeSettingsError> {
        guard let script = NSAppleScript(source: xcodeSettingsScript(processName: processName)) else {
            return .failure(.automationFailed(String(localized: "无法创建系统自动化脚本")))
        }
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        if let error, error.count > 0 {
            return .failure(.automationFailed(describe(error)))
        }
        switch result.stringValue {
        case "ok":
            return .success(())
        case "missing-settings-item":
            return .failure(.settingsItemNotFound)
        default:
            return .failure(.automationFailed(String(localized: "脚本未返回预期结果")))
        }
    }

    private static func describe(_ error: NSDictionary) -> String {
        if let message = error[NSAppleScript.errorMessage] as? String, !message.isEmpty {
            return message
        }
        if let number = error[NSAppleScript.errorNumber] as? Int {
            return String(localized: "错误码 \(number)")
        }
        return String(localized: "未知错误")
    }

    private static func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\\"'\\\"'"))'"
    }
}

public enum XcodeSettingsError: LocalizedError, Sendable {
    case cannotLaunch
    case accessibilityPermissionMissing
    case settingsItemNotFound
    case automationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .cannotLaunch:
            return String(localized: "无法打开该 Xcode。")
        case .accessibilityPermissionMissing:
            return String(localized: "需要辅助功能权限才能自动打开 Xcode 的 Settings 窗口，请在系统设置中授权后重试。")
        case .settingsItemNotFound:
            return String(localized: "没有在 Xcode 菜单中找到 Settings 项，请在 Xcode 中手动打开。")
        case let .automationFailed(detail):
            return String(localized: "无法自动打开 Xcode 的 Settings 窗口（\(detail)），请在 Xcode 中手动打开。")
        }
    }
}

@MainActor
public final class GlobalShortcutService {
    public static let shared = GlobalShortcutService()
    private static let hotKeyID = EventHotKeyID(signature: 0x58435357, id: 1)
    private var hotKey: EventHotKeyRef?
    private var eventHandler: EventHandlerRef?
    public var onPressed: (() -> Void)?

    @discardableResult
    public func start(using shortcut: GlobalShortcut = .default) -> Bool {
        if hotKey != nil { return true }
        let flags = NSEvent.ModifierFlags(rawValue: shortcut.modifierFlags)
        var modifiers: UInt32 = 0
        if flags.contains(.command) { modifiers |= UInt32(cmdKey) }
        if flags.contains(.option) { modifiers |= UInt32(optionKey) }
        if flags.contains(.control) { modifiers |= UInt32(controlKey) }
        if flags.contains(.shift) { modifiers |= UInt32(shiftKey) }
        guard modifiers != 0 else { return false }

        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let handlerStatus = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var receivedID = EventHotKeyID()
            let parameterStatus = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &receivedID
            )
            guard parameterStatus == noErr,
                  receivedID.signature == 0x58435357,
                  receivedID.id == 1 else { return OSStatus(eventNotHandledErr) }
            MainActor.assumeIsolated { GlobalShortcutService.shared.onPressed?() }
            return noErr
        }, 1, &eventType, nil, &eventHandler)
        guard handlerStatus == noErr, let eventHandler else { return false }

        var registeredHotKey: EventHotKeyRef?
        let registrationStatus = RegisterEventHotKey(
            UInt32(shortcut.keyCode), modifiers, Self.hotKeyID,
            GetApplicationEventTarget(), 0, &registeredHotKey
        )
        guard registrationStatus == noErr, let registeredHotKey else {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
            return false
        }
        hotKey = registeredHotKey
        return true
    }

    @discardableResult
    public func update(_ shortcut: GlobalShortcut) -> Bool {
        stop()
        return start(using: shortcut)
    }

    public func stop() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
        hotKey = nil
        eventHandler = nil
    }
}

public final class AppConfigurationStore: @unchecked Sendable {
    public static let shared = AppConfigurationStore()
    private let fileURL: URL

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.fileURL = base.appendingPathComponent("XcodeSwitcher", isDirectory: true).appendingPathComponent("configuration.json")
        }
    }

    public func load() -> AppConfiguration {
        guard let data = try? Data(contentsOf: fileURL) else {
            return AppConfiguration()
        }
        guard var configuration = try? JSONDecoder().decode(AppConfiguration.self, from: data) else {
            // Preserve an unreadable file before falling back to defaults so a
            // later manual recovery remains possible.
            backupExistingFile()
            return AppConfiguration()
        }
        configuration.migrate()
        return configuration
    }

    /// Writes the configuration and keeps a bounded history of previous versions.
    /// Throws so callers can surface a failure instead of silently losing edits.
    public func save(_ configuration: AppConfiguration) throws {
        var configuration = configuration
        configuration.migrate()
        let data = try Self.encoder.encode(configuration)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        backupExistingFile()
        try data.write(to: fileURL, options: .atomic)
    }

    public func export(_ configuration: AppConfiguration, to url: URL) throws {
        var configuration = configuration
        configuration.migrate()
        let data = try Self.encoder.encode(configuration)
        try data.write(to: url, options: .atomic)
    }

    public func `import`(from url: URL) throws -> AppConfiguration {
        var configuration = try JSONDecoder().decode(AppConfiguration.self, from: Data(contentsOf: url))
        configuration.migrate()
        return configuration
    }

    var backupURL: URL {
        fileURL.deletingPathExtension().appendingPathExtension("json.bak")
    }

    var backupDirectoryURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("backups", isDirectory: true)
    }

    public var hasBackup: Bool {
        FileManager.default.fileExists(atPath: backupURL.path)
    }

    public func restoreBackup() throws -> AppConfiguration {
        guard hasBackup else { throw CocoaError(.fileNoSuchFile) }
        let configuration = try `import`(from: backupURL)
        try save(configuration)
        return configuration
    }

    private func backupExistingFile() {
        guard let current = try? Data(contentsOf: fileURL) else { return }
        try? FileManager.default.createDirectory(at: backupDirectoryURL, withIntermediateDirectories: true)

        // The rolling `.bak` is what "恢复上次备份" restores, so it is always current.
        try? current.write(to: backupURL, options: .atomic)

        // The historical directory is capped, and content that is already archived
        // is not archived again, so repeated saves cannot grow it without bound.
        // The comparison checks every entry rather than only the newest one:
        // modification timestamps are not unique for rapid saves, so "newest"
        // cannot be relied on to identify the content that was last archived.
        let archived = historicalBackupURLs().contains { (try? Data(contentsOf: $0)) == current }
        if archived { return }
        // The timestamp prefix keeps the archive sorted chronologically; the
        // suffix keeps saves that land in the same microsecond distinct.
        let stamp = String(format: "%.6f", Date().timeIntervalSince1970)
        let suffix = String(UUID().uuidString.prefix(8))
        let historicalURL = backupDirectoryURL.appendingPathComponent("configuration-\(stamp)-\(suffix).json")
        try? current.write(to: historicalURL, options: .atomic)
        for stale in historicalBackupURLs().dropFirst(Self.historicalBackupLimit) {
            try? FileManager.default.removeItem(at: stale)
        }
    }

    /// Historical backups, newest first.
    private func historicalBackupURLs() -> [URL] {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: backupDirectoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return contents
            .filter { $0.lastPathComponent.hasPrefix("configuration-") && $0.pathExtension == "json" }
            .sorted { lhs, rhs in
                let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if lhsDate != rhsDate { return lhsDate > rhsDate }
                return lhs.lastPathComponent > rhs.lastPathComponent
            }
    }

    private static let historicalBackupLimit = 10

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
}
