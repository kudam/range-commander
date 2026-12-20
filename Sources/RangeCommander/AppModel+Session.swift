import Foundation
import CoreFoundation
import AppKit
import Combine
import Darwin
import SwiftUI
import UniformTypeIdentifiers

private struct SavedTab: Codable {
    let path: String
    let sortKey: String
    let sortAscending: Bool
    let viewMode: PanelViewMode
    let backHistory: [String]
    let forwardHistory: [String]

    private enum CodingKeys: String, CodingKey {
        case path, sortKey, sortAscending, viewMode, backHistory, forwardHistory
    }

    @MainActor
    init(_ panel: PanelModel) {
        path = (panel.outerArchiveURL?.deletingLastPathComponent() ?? panel.directory).standardizedFileURL.path
        sortKey = panel.sortOrder.key.rawValue
        sortAscending = panel.sortOrder.ascending
        viewMode = panel.viewMode
        backHistory = panel.savedLocalBackHistory
        forwardHistory = panel.savedLocalForwardHistory
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decode(String.self, forKey: .path)
        sortKey = try container.decode(String.self, forKey: .sortKey)
        sortAscending = try container.decode(Bool.self, forKey: .sortAscending)
        viewMode = (try? container.decode(PanelViewMode.self, forKey: .viewMode)) ?? .list
        backHistory = Self.decodeHistory(.backHistory, from: container)
        forwardHistory = Self.decodeHistory(.forwardHistory, from: container)
    }

    var sortOrder: FileSortOrder {
        FileSortOrder(key: FileSortKey(rawValue: sortKey) ?? .name, ascending: sortAscending)
    }

    // These are saved directories. Inferring their type would stat unopened mounts.
    var backHistoryURLs: [URL] { backHistory.map { URL(fileURLWithPath: $0, isDirectory: true) } }
    var forwardHistoryURLs: [URL] { forwardHistory.map { URL(fileURLWithPath: $0, isDirectory: true) } }

    private static func decodeHistory(
        _ key: CodingKeys,
        from container: KeyedDecodingContainer<CodingKeys>
    ) -> [String] {
        guard let paths = try? container.decode([String].self, forKey: key) else { return [] }
        return paths.compactMap { path in
            guard path.hasPrefix("/") else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
        }
    }
}

private struct SavedTabLayout: Codable {
    let left: [SavedTab]
    let right: [SavedTab]
    let leftActiveIndex: Int
    let rightActiveIndex: Int
    let activePanel: String
}
extension AppModel {
    private static let tabsSessionKey = "RangeCommander.tabs.v1"
    static let showHiddenLocalFilesKey = "RangeCommander.showHiddenLocalFiles.v1"
    func persistPanelSession() {
        let saved = SavedTabLayout(
            left: leftTabs.filter { !$0.isRemoteReadOnly }.map(SavedTab.init),
            right: rightTabs.filter { !$0.isRemoteReadOnly }.map(SavedTab.init),
            leftActiveIndex: savedActiveIndex(in: leftTabs, activeID: leftActiveTabID),
            rightActiveIndex: savedActiveIndex(in: rightTabs, activeID: rightActiveTabID),
            activePanel: activePanel == .left ? "left" : "right"
        )
        if let data = try? JSONEncoder().encode(saved) { sessionDefaults.set(data, forKey: Self.tabsSessionKey) }
    }
    private static func panelKey(_ panelID: PanelID, _ suffix: String) -> String {
        let name = panelID == .left ? "left" : "right"
        return "RangeCommander.panel.\(name).\(suffix)"
    }

    static func restoredShowHiddenLocalFiles(from defaults: UserDefaults) -> Bool {
        guard let value = defaults.object(forKey: showHiddenLocalFilesKey),
              let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }

    static func restoredActivePanel(defaults: UserDefaults) -> PanelID {
        guard let data = defaults.data(forKey: tabsSessionKey),
              let layout = try? JSONDecoder().decode(SavedTabLayout.self, from: data) else { return .left }
        return layout.activePanel == "right" ? .right : .left
    }

    static func restoredTabs(defaults: UserDefaults, home: URL, showHiddenLocalFiles: Bool) -> (
        left: [PanelModel], right: [PanelModel], leftActiveID: UUID, rightActiveID: UUID
    ) {
        if let data = defaults.data(forKey: tabsSessionKey),
           let layout = try? JSONDecoder().decode(SavedTabLayout.self, from: data) {
            func make(_ saved: [SavedTab]) -> [PanelModel] {
                saved.map {
                    PanelModel(
                        directory: URL(fileURLWithPath: $0.path, isDirectory: true),
                        sortOrder: $0.sortOrder,
                        viewMode: $0.viewMode,
                        backHistory: $0.backHistoryURLs,
                        forwardHistory: $0.forwardHistoryURLs,
                        showHiddenLocalFiles: showHiddenLocalFiles,
                        restoreFallback: .nearestExistingAncestor(home: home)
                    )
                }
            }
            let left = make(layout.left)
            let right = make(layout.right)
            let safeLeft = left.isEmpty ? [PanelModel(directory: home, showHiddenLocalFiles: showHiddenLocalFiles)] : left
            let safeRight = right.isEmpty ? [PanelModel(directory: home, showHiddenLocalFiles: showHiddenLocalFiles)] : right
            let leftIndex = min(max(layout.leftActiveIndex, 0), safeLeft.count - 1)
            let rightIndex = min(max(layout.rightActiveIndex, 0), safeRight.count - 1)
            return (safeLeft, safeRight, safeLeft[leftIndex].id, safeRight[rightIndex].id)
        }

        let left = PanelModel(
            directory: restoredPanelDirectory(for: .left, fallback: home, defaults: defaults),
            sortOrder: restoredSortOrder(for: .left, defaults: defaults),
            showHiddenLocalFiles: showHiddenLocalFiles,
            restoreFallback: .home(home)
        )
        let right = PanelModel(
            directory: restoredPanelDirectory(for: .right, fallback: home, defaults: defaults),
            sortOrder: restoredSortOrder(for: .right, defaults: defaults),
            showHiddenLocalFiles: showHiddenLocalFiles,
            restoreFallback: .home(home)
        )
        return ([left], [right], left.id, right.id)
    }

    private static func restoredPanelDirectory(
        for panelID: PanelID,
        fallback: URL,
        defaults: UserDefaults
    ) -> URL {
        guard let path = defaults.string(forKey: panelKey(panelID, "path")),
              path.hasPrefix("/") else { return fallback }
        let directory = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        // Validate during the bounded panel load, including mounts outside /Volumes.
        return directory
    }

    private static func restoredSortOrder(for panelID: PanelID, defaults: UserDefaults) -> FileSortOrder {
        guard let rawKey = defaults.string(forKey: panelKey(panelID, "sortKey")),
              let key = FileSortKey(rawValue: rawKey) else {
            return .nameAscending
        }
        return FileSortOrder(
            key: key,
            ascending: defaults.object(forKey: panelKey(panelID, "sortAscending")) as? Bool ?? true
        )
    }
}
