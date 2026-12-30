import AppKit
import Darwin
import Foundation
@testable import zshell

@main struct RemoteFileTabTests {
    @MainActor private static var checks = 0

    @MainActor private static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        checks += 1
        guard try condition() else {
            throw NSError(domain: "RemoteFileTabTests", code: checks, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }

    @MainActor private static func eventually(_ message: String, _ condition: () -> Bool) async throws {
        for _ in 0 ..< 500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(domain: "RemoteFileTabTests", code: 0, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func makePNG(red: UInt8, green: UInt8, blue: UInt8) throws -> Data {
        guard
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else {
            throw NSError(domain: "RemoteFileTabTests", code: -1, userInfo: [NSLocalizedDescriptionKey: "Could not allocate bitmap"])
        }
        for x in 0 ..< 2 {
            for y in 0 ..< 2 {
                rep.setColor(
                    NSColor(
                        deviceRed: CGFloat(red) / 255, green: CGFloat(green) / 255,
                        blue: CGFloat(blue) / 255, alpha: 1),
                    atX: x, y: y)
            }
        }
        guard let data = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "RemoteFileTabTests", code: -2, userInfo: [NSLocalizedDescriptionKey: "Could not encode PNG"])
        }
        return data
    }

    @MainActor private static func mountedImagePreview(in container: FileViewerContainerView) -> (ImagePreviewView, NSImageView)? {
        guard let preview = container.subviews.compactMap({ $0 as? ImagePreviewView }).first,
            let scrollView = preview.subviews.compactMap({ $0 as? NSScrollView }).first,
            let imageView = scrollView.documentView?.subviews.compactMap({ $0 as? NSImageView }).first
        else { return nil }
        return (preview, imageView)
    }

    private static func pixelColor(of image: NSImage?) -> (red: CGFloat, green: CGFloat, blue: CGFloat)? {
        guard let tiff = image?.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
            let color = rep.colorAt(x: 0, y: 0)?.usingColorSpace(.deviceRGB)
        else { return nil }
        return (color.redComponent, color.greenComponent, color.blueComponent)
    }

    @MainActor private static func updateContainer(_ container: FileViewerContainerView) {
        container.update(
            font: .monospacedSystemFont(ofSize: 12, weight: .regular),
            palette: .theme(dark: true),
            wrapLines: false,
            isFocused: false,
            showsSource: false,
            onFocused: {},
            onSplit: { _ in })
    }

    @MainActor static func main() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let path = root.appendingPathComponent("remote.txt")
        try Data("baseline".utf8).write(to: path)
        let service = RemoteFileService(transport: OpenSSHTransport(executableURL: URL(fileURLWithPath: CommandLine.arguments[2])))
        let remote = RemoteFileSource(endpoint: try SSHEndpoint(host: "fixture.invalid"), root: root.path)
        let settings = AppSettings.shared
        settings.remoteFileWritesEnabled = true
        let localDraftID = UUID()
        let localRecord = EditorDraftRecord(
            id: localDraftID, source: .file(path: path.path), text: "local backup must survive",
            baseline: try FileSaveCoordinator.read(path: path.path))
        try EditorDraftStore.shared.archive.flush([localRecord])
        let file = FileTab(path: path.path, source: .remote(remote), remoteFiles: service, draftID: localDraftID, recoveringDraft: true)
        try await eventually("Remote file did not load") {
            if case .text = file.content { return file.allowsEditing }; return false
        }
        try require(
            file.text == "baseline" && file.displayPath == "fixture.invalid:" + path.path,
            "Remote reads keep the host attached and ignore local recovery records")
        file.text = "draft"
        file.refreshDirtyState()
        try require(
            file.draftSnapshot() == nil && PaneContent.file(file).draftID == nil,
            "Remote drafts do not enter the local-only archive or session draft IDs")
        file.discardDraftBackup()
        let retained = try await EditorDraftStore.shared.archive.load(localDraftID)
        try require(retained?.text == localRecord.text, "Remote discard cannot remove an unrelated local backup")
        let saved = await PaneContent.file(file).saveAndWait()
        try require(saved && !file.isDirty && file.saveError == nil, "Async pane save waits for SSH completion")
        try require(try String(contentsOf: path, encoding: .utf8) == "draft", "Async save writes the draft bytes")
        try Data("agent edit".utf8).write(to: path)
        file.text = "unsaved draft"
        file.refreshDirtyState()
        var conflicts = 0
        file.save { _, _ in
            conflicts += 1; return .keepDraft
        }
        try await eventually("Remote conflict did not settle") { !file.isSaving }
        try require(conflicts == 1 && file.isDirty && file.text == "unsaved draft", "Conflict retains dirty text without opening a dialog")
        try require(try String(contentsOf: path, encoding: .utf8) == "agent edit", "Conflict preserves the external writer")
        file.save { _, _ in .reload }
        try await eventually("Remote reload did not settle") { !file.isDirty && file.text == "agent edit" }
        try require(!file.isDirty, "Reload can discard exactly the compared draft")
        file.text = "disabled draft"
        file.refreshDirtyState()
        settings.remoteFileWritesEnabled = false
        try await eventually("Remote write setting did not apply") { !file.allowsEditing }
        let disabledSave = await file.saveAndWait()
        try require(!disabledSave && file.isDirty, "Disabling writes preserves unsaved drafts and rejects saving")
        settings.remoteFileWritesEnabled = true
        try await eventually("Remote write setting did not recover") { file.allowsEditing }
        file.save { _, _ in .overwrite }
        file.close()
        try await eventually("Cancelled save did not settle") { !file.isSaving }
        try require(try String(contentsOf: path, encoding: .utf8) == "agent edit", "Closing cancels a save before its SSH operation starts")
        let unavailable = FileTab(path: path.path, source: .unavailableRemote, remoteFiles: service)
        try require(
            {
                if case .unavailable = unavailable.content { return true }; return false
            }(),
            "An unavailable remote source never loads a matching local path")
        try require(!FileSource.local.sharesFilesystem(with: .remote(remote)), "Remote renames cannot propagate into local projects")
        let other = RemoteFileSource(endpoint: try SSHEndpoint(host: "other.invalid"), root: root.path)
        try require(
            !FileSource.remote(remote).sharesFilesystem(with: .remote(other)), "Remote renames cannot cross hosts with matching paths")
        unavailable.close()

        // Remote image reload updates imageData, bumps reloadRevision, and rebuilds ImagePreviewView.
        let imagePath = root.appendingPathComponent("preview.png")
        let redPNG = try makePNG(red: 255, green: 0, blue: 0)
        let greenPNG = try makePNG(red: 0, green: 255, blue: 0)
        try redPNG.write(to: imagePath)
        let imageTab = FileTab(path: imagePath.path, source: .remote(remote), remoteFiles: service)
        defer { imageTab.close() }
        try await eventually("Remote image did not load") {
            if case .image = imageTab.content { return true }; return false
        }
        let imageContainer = FileViewerContainerView(file: imageTab)
        updateContainer(imageContainer)
        guard let (firstPreview, firstImageView) = mountedImagePreview(in: imageContainer),
            let firstColor = pixelColor(of: firstImageView.image)
        else {
            throw NSError(domain: "RemoteFileTabTests", code: -3, userInfo: [NSLocalizedDescriptionKey: "Initial ImagePreviewView missing"])
        }
        try require(firstColor.red > 0.8 && firstColor.green < 0.2, "Initial remote PNG renders red pixels")
        let imageRevision = imageTab.reloadRevision
        try greenPNG.write(to: imagePath)
        imageTab.reloadFromDiskIfClean()
        try await eventually("Remote image did not reload") { imageTab.reloadRevision != imageRevision }
        try require(!imageTab.isDirty && imageTab.saveError == nil, "Remote image reload stays clean")
        updateContainer(imageContainer)
        guard let (secondPreview, secondImageView) = mountedImagePreview(in: imageContainer),
            let secondColor = pixelColor(of: secondImageView.image)
        else {
            throw NSError(
                domain: "RemoteFileTabTests", code: -4, userInfo: [NSLocalizedDescriptionKey: "Reloaded ImagePreviewView missing"])
        }
        try require(secondPreview !== firstPreview, "Image reload rebuilds ImagePreviewView on reloadRevision bump")
        try require(secondColor.green > 0.8 && secondColor.red < 0.2, "Reloaded remote PNG renders updated green pixels")

        // Dirty remote text tab hitting a conflict with a binary server file keeps its draft and reports saveError.
        let binaryPath = root.appendingPathComponent("turns-binary.txt")
        try Data("original text".utf8).write(to: binaryPath)
        let textTab = FileTab(path: binaryPath.path, source: .remote(remote), remoteFiles: service)
        defer { textTab.close() }
        try await eventually("Text tab for binary conflict did not load") {
            if case .text = textTab.content { return textTab.allowsEditing }; return false
        }
        textTab.text = "local unsaved draft"
        textTab.refreshDirtyState()
        try Data([0x00, 0x01, 0x02, 0x03]).write(to: binaryPath)
        let preConflictRevision = textTab.reloadRevision
        var binaryConflictSawPrompt = false
        textTab.save { _, _ in
            binaryConflictSawPrompt = true
            return .reload
        }
        try await eventually("Binary conflict reload did not report saveError") {
            !textTab.isSaving && textTab.saveError != nil
        }
        try require(binaryConflictSawPrompt, "Binary server edit triggers a save conflict")
        try require(
            {
                if case .text = textTab.content { return true }; return false
            }() && textTab.isDirty && textTab.text == "local unsaved draft" && textTab.reloadRevision == preConflictRevision,
            "Reloading a dirty remote text tab after it turned binary preserves the draft and sets saveError")

        // Clean remote text tab reloaded after turning binary transitions cleanly to unavailable.
        let cleanBinaryPath = root.appendingPathComponent("clean-turns-binary.txt")
        try Data("clean text".utf8).write(to: cleanBinaryPath)
        let cleanTab = FileTab(path: cleanBinaryPath.path, source: .remote(remote), remoteFiles: service)
        defer { cleanTab.close() }
        try await eventually("Clean text tab did not load") {
            if case .text = cleanTab.content { return true }; return false
        }
        let preBinaryRevision = cleanTab.reloadRevision
        try Data([0x00, 0x01, 0x02, 0x03]).write(to: cleanBinaryPath)
        cleanTab.reloadFromDiskIfClean()
        try await eventually("Clean text tab did not transition to unavailable") {
            if case .unavailable = cleanTab.content { return true }; return false
        }
        try require(
            !cleanTab.isDirty && cleanTab.saveError == nil && cleanTab.reloadRevision != preBinaryRevision,
            "Clean remote text tab turning binary transitions to unavailable with isDirty false and bumped revision")

        // Closing a remote FileTab cancels its detached capability probe and terminates SSH promptly.
        let sleepingSSH = URL(fileURLWithPath: CommandLine.arguments[3])
        let pidFile = URL(fileURLWithPath: CommandLine.arguments[4])
        try? FileManager.default.removeItem(at: pidFile)
        let sleepingService = RemoteFileService(transport: OpenSSHTransport(executableURL: sleepingSSH, timeout: 15))
        let probeTab = FileTab(path: path.path, source: .remote(remote), remoteFiles: sleepingService)
        var probePID: pid_t = 0
        defer {
            probeTab.close()
            if probePID > 0 { _ = Darwin.kill(probePID, SIGKILL) }
        }
        try await eventually("Sleeping FileTab capability probe did not start") {
            guard let raw = try? String(contentsOf: pidFile, encoding: .utf8),
                let parsed = pid_t(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                parsed > 0
            else { return false }
            probePID = parsed
            return Darwin.kill(parsed, 0) == 0
        }
        let closeStart = ContinuousClock.now
        probeTab.close()
        try await eventually("Sleeping FileTab SSH probe was not terminated") {
            Darwin.kill(probePID, 0) != 0 && errno == ESRCH
        }
        let closeElapsed = ContinuousClock.now - closeStart
        probePID = 0
        try require(closeElapsed < .seconds(2), "Closing FileTab terminated sleeping SSH capability probe within 2s")
        try require(
            !probeTab.allowsEditing && probeTab.saveError == nil,
            "Cancelled capability probe does not report unsupported or enable editing")

        try require(NSApp.windows.allSatisfy { !$0.isVisible }, "The model probe never creates visible windows")
        print("Remote FileTab: \(checks) checks passed; prohibited activation, no windows or input events")
    }
}
