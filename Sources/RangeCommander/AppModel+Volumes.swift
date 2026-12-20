import Foundation

/// Unmounts and ejects a local volume off the main actor. Tests inject a fake and never touch a
/// real volume.
typealias VolumeUnmounter = @Sendable (URL) async throws -> Void

extension AppModel {
    /// Unmounts the volume and, if it is on an ejectable disk, every partition of that disk before
    /// ejecting it.
    nonisolated static let systemVolumeUnmounter: VolumeUnmounter = { url in
        try await FileManager.default.unmountVolume(at: url, options: [.allPartitionsAndEjectDisk, .withoutUI])
    }

    /// Ejects off the main actor. Panels stay where they are until the eject succeeds, and a
    /// repeated request for the same volume does nothing while one runs (it then returns nil).
    @discardableResult
    func ejectVolume(_ volume: LocalVolume) -> Task<Void, Never>? {
        guard !ejectingVolumeIDs.contains(volume.id) else { return nil }
        ejectingVolumeIDs.insert(volume.id)
        let url = volume.url
        let unmount = volumeUnmounter
        return Task { @MainActor [weak self] in
            // Capturing the footprint reads the mount point, which can hang on a network volume.
            let footprint = await Task.detached { FileMutationFootprint([url]) }.value
            guard let self else { return }
            defer { self.ejectingVolumeIDs.remove(volume.id) }
            guard !self.isUsingVolume(url, footprint: footprint) else {
                self.presentError(L10n.string("volume.eject.inUse", volume.name))
                return
            }
            do {
                try await unmount(url)
                // The unmount notification does the same; doing it now does not depend on its timing.
                self.handleVolumeUnmount(url)
            } catch {
                self.presentError(L10n.string("volume.eject.failed", volume.name, error.localizedDescription))
            }
        }
    }

    /// The Go menu's Places and disks entries act like the shared bar's buttons: on the active
    /// panel, leaving a remote location first. As with the bar, switching the active tab or
    /// panel before a network volume answers drops the navigation.
    func openVolumeFromMenu(_ volume: LocalVolume) {
        let panelID = activePanel
        activate(panelID)
        if active.isRemoteReadOnly { disconnectRemote(from: panelID) }
        volumeMenuNavigationTask?.cancel()
        volumeMenuNavigationTask = volumeStore.open(volume, in: active) { [weak self] panel in
            self?.active === panel
        }
    }

    func handleVolumeUnmount(_ url: URL) {
        for panel in leftTabs + rightTabs { panel.handleUnmount(of: url) }
        for viewer in viewers { viewer.sourceDidUnmount(url) }
    }

    /// File changes, including those without recorded paths, and folder scans whose roots are known.
    private func isUsingVolume(_ volumeURL: URL, footprint: FileMutationFootprint) -> Bool {
        if (try? validateMutationFootprint(footprint)) == nil { return true }
        var scannedRoots: [URL] = []
        if folderComparisonTask != nil || folderCopyTask != nil, let snapshot = folderComparisonPresentation?.snapshot {
            scannedRoots += [snapshot.leftRoot, snapshot.rightRoot]
        }
        if folderSizeTask != nil, let directory = folderSizePresentation?.directory { scannedRoots.append(directory) }
        scannedRoots += folderSizeColumnRoots
        // Paths only: reading a scanned root on the main actor could hang as well.
        return scannedRoots.contains {
            PanelModel.isInsideVolume($0, volume: volumeURL) || PanelModel.isInsideVolume(volumeURL, volume: $0)
        }
    }
}
