import AppKit
import Foundation
import UniformTypeIdentifiers
import XCTest
@testable import XcodeSwitcher
@testable import XcodeSwitcherKit

final class SimulatorParsingTests: XCTestCase {
    func testParsesAndSortsSimulatorDevices() throws {
        let data = Data(#"{"devices":{"com.apple.CoreSimulator.SimRuntime.iOS-17-0":[{"udid":"B","name":"iPhone 15","state":"Booted","isAvailable":true},{"udid":"A","name":"iPhone 14","state":"Shutdown","isAvailable":true}]}}"#.utf8)
        let devices = XcodeTooling.parseSimulatorDevices(data: data)
        XCTAssertEqual(devices.map(\.name), ["iPhone 14", "iPhone 15"])
        XCTAssertTrue(devices.last?.isBooted == true)
        XCTAssertEqual(devices.first?.runtimeID, "com.apple.CoreSimulator.SimRuntime.iOS-17-0")
    }

    func testParsesAndSortsSimulatorDeviceTypes() throws {
        let data = Data(#"{"devicetypes":[{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17","name":"iPhone 17","productFamily":"iPhone"},{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPad-Pro","name":"iPad Pro","productFamily":"iPad"},{"identifier":"com.apple.CoreSimulator.SimDeviceType.iPhone-17","name":"iPhone 17","productFamily":"iPhone"}]}"#.utf8)
        let types = XcodeTooling.parseSimulatorDeviceTypes(data: data)

        XCTAssertEqual(types.map(\.name), ["iPad Pro", "iPhone 17"], "应按名称排序，且重复标识符只留一条")
        XCTAssertEqual(types.last?.productFamily, "iPhone")
    }

    func testSimulatorDeviceTypesWithoutProductFamilyAreKept() throws {
        let data = Data(#"{"devicetypes":[{"identifier":"x","name":"Something"}]}"#.utf8)
        let types = XcodeTooling.parseSimulatorDeviceTypes(data: data)

        XCTAssertEqual(types.count, 1, "缺字段的条目仍应可用，只是没有族别")
        XCTAssertEqual(types.first?.productFamily, "")
    }

    func testParsesRuntimeSupportedDeviceTypes() throws {
        let data = Data(#"{"runtimes":[{"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-26-3","name":"iOS 26.3","version":"26.3","buildversion":"23D8133","platform":"iOS","supportedArchitectures":["arm64"],"isAvailable":true,"supportedDeviceTypes":["com.apple.CoreSimulator.SimDeviceType.iPhone-17"]},{"identifier":"com.apple.CoreSimulator.SimRuntime.watchOS-26-3","name":"watchOS 26.3","version":"26.3","isAvailable":true}]}"#.utf8)
        let runtimes = XcodeTooling.parseSimulatorRuntimes(data: data)

        let iOS = try XCTUnwrap(runtimes.first { $0.id.contains("iOS-26-3") })
        XCTAssertEqual(iOS.supportedDeviceTypes, ["com.apple.CoreSimulator.SimDeviceType.iPhone-17"])
        XCTAssertEqual(iOS.build, "23D8133")
        XCTAssertEqual(iOS.platform, .iOS)
        XCTAssertEqual(iOS.supportedArchitectures, ["arm64"])
        let watch = try XCTUnwrap(runtimes.first { $0.id.contains("watchOS") })
        XCTAssertTrue(watch.supportedDeviceTypes.isEmpty, "运行系统没说支持哪些设备类型时留空，而不是猜")
        XCTAssertNil(watch.platform, "缺少平台字段时不从名称猜测")
    }

    func testRuntimeTransferArgumentsUseTheSelectedXcodeEnvironmentAndExactVersion() throws {
        let runtime = SimulatorRuntime(
            id: "com.apple.CoreSimulator.SimRuntime.iOS-27-3",
            name: "iOS 27.3",
            version: "27.3",
            build: "24C5037i",
            platform: .iOS,
            supportedArchitectures: ["arm64"],
            isAvailable: true
        )
        let destination = URL(fileURLWithPath: "/tmp/runtime export")

        XCTAssertEqual(
            XcodeTooling.runtimeExportArguments(runtime: runtime, destination: destination),
            ["-downloadPlatform", "iOS", "-exportPath", "/tmp/runtime export", "-buildVersion", "27.3"]
        )
        XCTAssertEqual(
            XcodeTooling.runtimeImportArguments(packageURL: URL(fileURLWithPath: "/tmp/iOS 27.3.exportedBundle")),
            ["-importPlatform", "/tmp/iOS 27.3.exportedBundle"]
        )
    }

    func testAdministratorImportScriptQuotesDeveloperAndPackagePaths() {
        let installation = XcodeInstallation(
            appURL: URL(fileURLWithPath: "/Applications/Xcode Developer's Beta.app"),
            version: "27.3",
            build: "24C5037i"
        )
        let script = XcodeTooling.runtimeAdministratorImportScript(
            packageURL: URL(fileURLWithPath: "/tmp/User's Runtime.exportedBundle"),
            installation: installation
        )
        let command = XcodeTooling.runtimeAdministratorImportCommand(
            packageURL: URL(fileURLWithPath: "/tmp/User's Runtime.exportedBundle"),
            installation: installation
        )

        XCTAssertTrue(script.hasPrefix("do shell script \""))
        XCTAssertTrue(script.hasSuffix("\" with administrator privileges"))
        XCTAssertTrue(command.contains("DEVELOPER_DIR="))
        XCTAssertTrue(command.contains("/usr/bin/xcodebuild"))
        XCTAssertTrue(command.contains("-importPlatform"))
        // Execute only a harmless probe in place of xcodebuild; never authorize
        // or import a runtime. Compare arguments after the shell has parsed them.
        let probe = #"'/bin/sh' '-c' 'printf "%s\n" "$DEVELOPER_DIR" "$@"' 'runtime-probe'"#
        let parsed = ProcessRunner.run(
            executable: "/bin/sh",
            arguments: ["-c", command.replacingOccurrences(of: "'/usr/bin/xcodebuild'", with: probe)]
        )
        XCTAssertTrue(parsed.succeeded, parsed.failureDescription)
        XCTAssertEqual(parsed.stdout, [
            installation.developerURL.path,
            "-importPlatform",
            "/tmp/User's Runtime.exportedBundle"
        ].joined(separator: "\n"))
    }

    func testAdministratorImportTreatsShellMetacharactersAsLiteralPath() {
        let installation = XcodeInstallation(
            appURL: URL(fileURLWithPath: "/Applications/Xcode.app"), version: "27.3", build: "build"
        )
        for name in ["a'; printf INJECTION_MARKER; 'b", "space and 中文", "$(printf SUBSTITUTION_MARKER)", "`printf BACKTICK_MARKER`"] {
            let packageURL = URL(fileURLWithPath: "/tmp").appendingPathComponent(name + ".exportedBundle")
            let command = XcodeTooling.runtimeAdministratorImportCommand(packageURL: packageURL, installation: installation)
            let parsed = ProcessRunner.run(
                executable: "/bin/sh",
                arguments: ["-c", command.replacingOccurrences(of: "'/usr/bin/xcodebuild'", with: #"'/usr/bin/printf' '%s\n'"#)]
            )
            XCTAssertTrue(parsed.succeeded, parsed.failureDescription)
            XCTAssertEqual(parsed.stdout, "-importPlatform\n" + packageURL.path)
        }
    }

    func testParsesAndValidatesExportedRuntimeMetadata() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RuntimeMetadataTests-\(UUID().uuidString)")
            .appendingPathExtension("exportedBundle")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let plist: [String: Any] = [
            "MobileAssetProperties": [
                "Architectures": ["arm64"],
                "Build": "24C5037i",
                "SimulatorVersion": "27.3"
            ]
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: directory.appendingPathComponent("ExportedMetadata.plist"))

        let metadata = try XcodeTooling.exportedRuntimeMetadata(at: directory)
        XCTAssertEqual(metadata.version, "27.3")
        XCTAssertEqual(metadata.build, "24C5037i")
        XCTAssertEqual(metadata.architectures, ["arm64"])

        let matching = SimulatorRuntime(
            id: "runtime", name: "iOS 27.3", version: "27.3", build: "24C5037i",
            platform: .iOS, isAvailable: true
        )
        XCTAssertNoThrow(try XcodeTooling.validateExportedRuntime(at: directory, matches: matching))

        let wrongBuild = SimulatorRuntime(
            id: "runtime", name: "iOS 27.3", version: "27.3", build: "24C5037a",
            platform: .iOS, isAvailable: true
        )
        XCTAssertThrowsError(try XcodeTooling.validateExportedRuntime(at: directory, matches: wrongBuild))
    }

    func testRuntimePackageDiscoveryTreatsExportedBundleAsOnePackage() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RuntimePackageDiscovery-\(UUID().uuidString)")
        let bundle = root.appendingPathComponent("iOS.exportedBundle")
        try FileManager.default.createDirectory(
            at: bundle.appendingPathComponent("Restore"),
            withIntermediateDirectories: true
        )
        try Data().write(to: bundle.appendingPathComponent("Restore/runtime.dmg"))
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertEqual(
            try XcodeTooling.singleRuntimePackage(in: root).lastPathComponent,
            bundle.lastPathComponent
        )

        try Data().write(to: root.appendingPathComponent("another.dmg"))
        XCTAssertThrowsError(try XcodeTooling.singleRuntimePackage(in: root))
    }

    func testZipEntryValidationRejectsAbsoluteAndParentPaths() {
        XCTAssertTrue(XcodeTooling.zipEntryPathsAreSafe("iOS.exportedBundle/ExportedMetadata.plist\n"))
        XCTAssertFalse(XcodeTooling.zipEntryPathsAreSafe("../escape\n"))
        XCTAssertFalse(XcodeTooling.zipEntryPathsAreSafe("folder\\..\\escape\n"))
        XCTAssertFalse(XcodeTooling.zipEntryPathsAreSafe("/tmp/escape\n"))
        XCTAssertTrue(XcodeTooling.zipEntryTypesAreSafe("-rw-r--r--  3.0 unx  7 tx  7 stor 24-Nov-26 payload"))
        XCTAssertFalse(XcodeTooling.zipEntryTypesAreSafe("lrwxr-xr-x  3.0 unx  4 tx  4 stor 24-Nov-26 escape"))
    }

    func testExtractedArchiveRejectsSymbolicLinks() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RuntimeArchiveSafety-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("escape"),
            withDestinationURL: URL(fileURLWithPath: "/tmp")
        )

        XCTAssertThrowsError(try XcodeTooling.validateExtractedArchive(at: root))
    }

    func testRuntimeArchiveRoundTripPreservesOneImportablePackage() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RuntimeArchiveRoundTrip-\(UUID().uuidString)")
        let source = root.appendingPathComponent("source", isDirectory: true)
        let bundle = source.appendingPathComponent("iOS-27.3.exportedBundle", isDirectory: true)
        let archive = root.appendingPathComponent("iOS-27.3.zip")
        let extracted = root.appendingPathComponent("extracted", isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: bundle.appendingPathComponent("payload"))
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("previous export".utf8).write(to: archive)
        let archiveResult = try XcodeTooling.finalizeRuntimeExport(
            packageURL: bundle, destination: archive, format: .zip, replaceExisting: true
        )
        XCTAssertTrue(archiveResult.succeeded, archiveResult.failureDescription)
        XCTAssertNoThrow(try XcodeTooling.validateZipArchiveEntries(at: archive))
        let extractResult = XcodeTooling.extractRuntimeArchive(archiveURL: archive, destination: extracted)
        XCTAssertTrue(extractResult.succeeded, extractResult.failureDescription)

        let importedPackage = try XcodeTooling.validateExtractedArchive(at: extracted)
        XCTAssertEqual(importedPackage.lastPathComponent, bundle.lastPathComponent)
        XCTAssertEqual(
            try Data(contentsOf: importedPackage.appendingPathComponent("payload")),
            Data("fixture".utf8)
        )
    }

    func testFailedAndCancelledArchivesPreservePreviousExportAndCleanPartialOutput() throws {
        let root = try makeRuntimeTransferTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let package = root.appendingPathComponent("iOS.exportedBundle", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
        let destination = root.appendingPathComponent("iOS.zip")
        let oldData = Data("previous export".utf8)
        try oldData.write(to: destination)

        for result in [
            ProcessResult(status: 1, stdout: "", stderr: "No space left on device"),
            ProcessResult(status: -1, stdout: "", stderr: "", cancelled: true)
        ] {
            let actual = try XcodeTooling.finalizeRuntimeExport(
                packageURL: package, destination: destination, format: .zip, replaceExisting: true,
                archive: { _, temporaryOutput in
                    try? Data("incomplete archive".utf8).write(to: temporaryOutput)
                    return result
                }
            )
            XCTAssertFalse(actual.succeeded)
            XCTAssertEqual(actual.cancelled, result.cancelled)
            XCTAssertEqual(try Data(contentsOf: destination), oldData)
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), ["iOS.exportedBundle", "iOS.zip"])
        }
    }

    func testCancellationAfterArchivingPreservesPreviousExport() async throws {
        let root = try makeRuntimeTransferTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let package = root.appendingPathComponent("iOS.exportedBundle", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
        let destination = root.appendingPathComponent("iOS.zip")
        let oldData = Data("previous export".utf8)
        try oldData.write(to: destination)
        let result = try await Task.detached {
            try XcodeTooling.finalizeRuntimeExport(
                packageURL: package, destination: destination, format: .zip, replaceExisting: true,
                archive: { _, temporaryOutput in
                    try? Data("completed archive".utf8).write(to: temporaryOutput)
                    withUnsafeCurrentTask { $0?.cancel() }
                    return ProcessResult(status: 0, stdout: "", stderr: "")
                }
            )
        }.value
        XCTAssertTrue(result.cancelled)
        XCTAssertEqual(try Data(contentsOf: destination), oldData)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), ["iOS.exportedBundle", "iOS.zip"])
    }

    func testNativeRuntimePublicationReplacesNonemptyBundleOnlyOnSuccess() throws {
        let root = try makeRuntimeTransferTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let package = root.appendingPathComponent("staged.exportedBundle", isDirectory: true)
        let destination = root.appendingPathComponent("iOS.exportedBundle", isDirectory: true)
        for directory in [package, destination] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        try Data("new payload".utf8).write(to: package.appendingPathComponent("payload"))
        let oldData = Data("previous export".utf8)
        try oldData.write(to: destination.appendingPathComponent("payload"))

        XCTAssertThrowsError(try XcodeTooling.finalizeRuntimeExport(
            packageURL: package, destination: destination, format: .nativeBundle, replaceExisting: false
        ))
        XCTAssertThrowsError(try XcodeTooling.finalizeRuntimeExport(
            packageURL: root.appendingPathComponent("missing.exportedBundle"),
            destination: destination, format: .nativeBundle, replaceExisting: true
        ))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("payload")), oldData)

        let result = try XcodeTooling.finalizeRuntimeExport(
            packageURL: package, destination: destination, format: .nativeBundle, replaceExisting: true
        )
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("payload")), Data("new payload".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: package.path))
    }

    func testNativeRuntimePublicationCreatesANewDestination() throws {
        let root = try makeRuntimeTransferTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let package = root.appendingPathComponent("staged.exportedBundle", isDirectory: true)
        let destination = root.appendingPathComponent("new.exportedBundle", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
        try Data("payload".utf8).write(to: package.appendingPathComponent("payload"))
        let result = try XcodeTooling.finalizeRuntimeExport(
            packageURL: package, destination: destination, format: .nativeBundle, replaceExisting: false
        )
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("payload")), Data("payload".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: package.path))
    }

    @MainActor
    func testRuntimeImportPanelAllowsOrdinaryBundleDirectories() {
        _ = NSApplication.shared
        let panel = InstallationStore.makeRuntimeImportPanel()
        XCTAssertTrue(panel.canChooseFiles)
        XCTAssertTrue(panel.canChooseDirectories)
        XCTAssertFalse(panel.allowsMultipleSelection)
        XCTAssertTrue(panel.allowedContentTypes.contains(.folder))
    }

    func testRuntimeImportAcceptsValidDirectoryAndRejectsOtherDirectoriesAndInvalidMetadata() throws {
        let root = try makeRuntimeTransferTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = root.appendingPathComponent("iOS.exportedBundle", isDirectory: true)
        let unsupported = root.appendingPathComponent("ordinary-folder", isDirectory: true)
        let fakeZip = root.appendingPathComponent("directory.zip", isDirectory: true)
        for directory in [bundle, unsupported, fakeZip] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        XCTAssertThrowsError(try XcodeTooling.validateRuntimeImportPackage(at: bundle))
        XCTAssertThrowsError(try XcodeTooling.validateRuntimeImportPackage(at: unsupported))
        XCTAssertThrowsError(try XcodeTooling.validateRuntimeImportPackage(at: fakeZip))
        let fakeBundle = root.appendingPathComponent("file.exportedBundle")
        try Data("not a directory".utf8).write(to: fakeBundle)
        XCTAssertThrowsError(try XcodeTooling.validateRuntimeImportPackage(at: fakeBundle))
        let metadata: [String: Any] = ["MobileAssetProperties": ["SimulatorVersion": "27.3", "Build": "24C5037i"]]
        try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0)
            .write(to: bundle.appendingPathComponent("ExportedMetadata.plist"))
        XCTAssertNoThrow(try XcodeTooling.validateRuntimeImportPackage(at: bundle))
        for ext in ["zip", "dmg"] {
            let file = root.appendingPathComponent("runtime." + ext)
            try Data("fixture".utf8).write(to: file)
            XCTAssertNoThrow(try XcodeTooling.validateRuntimeImportPackage(at: file))
        }
    }

    private func makeRuntimeTransferTestDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RuntimeTransferTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    func testZipValidationRejectsSymbolicLinkBeforeExtraction() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RuntimeArchiveSymlink-\(UUID().uuidString)")
        let bundle = root.appendingPathComponent("iOS.exportedBundle", isDirectory: true)
        let archive = root.appendingPathComponent("iOS.zip")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: bundle.appendingPathComponent("escape"),
            withDestinationURL: URL(fileURLWithPath: "/tmp")
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let archiveResult = XcodeTooling.archiveRuntime(packageURL: bundle, destination: archive)
        XCTAssertTrue(archiveResult.succeeded, archiveResult.failureDescription)
        XCTAssertThrowsError(try XcodeTooling.validateZipArchiveEntries(at: archive))
    }

    func testMalformedSimulatorJSONYieldsNothingRatherThanCrashing() throws {
        XCTAssertTrue(XcodeTooling.parseSimulatorDeviceTypes(data: Data("not json".utf8)).isEmpty)
        XCTAssertTrue(XcodeTooling.parseSimulatorRuntimes(data: Data("{}".utf8)).isEmpty)
    }

    /// Verified against the real `simctl`: deleting an identifier that no longer
    /// resolves exits 2 and prints these two lines on stderr. They have to survive
    /// as the *reason* for the failure — dropping them is what left the UI saying
    /// only 「清理失败：iOS 27.0 (24A5380i)」.
    func testDeletionReasonKeepsSimctlsMessageOnOneLine() {
        let result = ProcessResult(
            status: 2,
            stdout: "",
            stderr: "No runtime disk images or bundles found matching 'CF787131'. Try 'runtime list'.\nNo matching images found to delete\n"
        )

        XCTAssertEqual(
            XcodeTooling.deletionReason(result),
            "No runtime disk images or bundles found matching 'CF787131'. Try 'runtime list'. No matching images found to delete",
            "状态栏只有一行，simctl 的两行要折成一行而不是被截掉"
        )
    }

    func testDeletionReasonFallsBackWhenSimctlSaysNothing() {
        let result = ProcessResult(status: 1, stdout: "", stderr: "")

        // The fallback is `failureDescription` itself, so compare against that rather
        // than a translated literal: spelling the key with the exit code baked in
        // (`…（退出码 1）。`) does not match the real key (`…（退出码 %lld）。`), and the
        // lookup silently falls back to the source text.
        XCTAssertEqual(XcodeTooling.deletionReason(result), result.failureDescription)
        XCTAssertFalse(result.failureDescription.isEmpty)
    }

    /// The platform decides two things: which `-downloadPlatform` value is passed, and
    /// whether an installed runtime counts as "this platform already has one". visionOS
    /// is the case worth pinning down — its runtime identifiers use Apple's `xrOS`
    /// spelling, while the download name is `visionOS`.
    func testPlatformsRecogniseOnlyTheirOwnRuntimes() {
        XCTAssertEqual(SimulatorPlatform.allCases.map(\.rawValue), ["iOS", "watchOS", "tvOS", "visionOS"])

        XCTAssertTrue(SimulatorPlatform.iOS.owns(runtimeIdentifier: "com.apple.CoreSimulator.SimRuntime.iOS-26-3"))
        XCTAssertTrue(SimulatorPlatform.watchOS.owns(runtimeIdentifier: "com.apple.CoreSimulator.SimRuntime.watchOS-26-3"))
        XCTAssertTrue(SimulatorPlatform.tvOS.owns(runtimeIdentifier: "com.apple.CoreSimulator.SimRuntime.tvOS-26-3"))
        XCTAssertTrue(SimulatorPlatform.visionOS.owns(runtimeIdentifier: "com.apple.CoreSimulator.SimRuntime.xrOS-26-0"))
        XCTAssertTrue(SimulatorPlatform.visionOS.owns(runtimeIdentifier: "com.apple.CoreSimulator.SimRuntime.visionOS-26-0"))

        // `watchOS`/`tvOS` must not be read as iOS: neither spelling contains "ios".
        XCTAssertFalse(SimulatorPlatform.iOS.owns(runtimeIdentifier: "com.apple.CoreSimulator.SimRuntime.watchOS-26-3"))
        XCTAssertFalse(SimulatorPlatform.iOS.owns(runtimeIdentifier: "com.apple.CoreSimulator.SimRuntime.tvOS-26-3"))
        XCTAssertFalse(SimulatorPlatform.watchOS.owns(runtimeIdentifier: "com.apple.CoreSimulator.SimRuntime.iOS-26-3"))
    }
}
