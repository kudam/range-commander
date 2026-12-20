import Foundation
import CoreFoundation
import AppKit
import Combine
import Darwin
import SwiftUI
import UniformTypeIdentifiers

struct FavoriteFolder: Identifiable, Equatable {
    let url: URL

    var id: String { url.path }
    var path: String { url.path }
    var name: String { url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent }
}
@MainActor
final class FavoriteFolders: ObservableObject {
    @Published private(set) var folders: [FavoriteFolder]

    private let defaults: UserDefaults
    private let key = "RangeCommander.favoriteFolders.v1"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let paths = defaults.stringArray(forKey: key) ?? []
        var seen = Set<String>()
        folders = paths.compactMap { path in
            // Restoring a favorite must not stat a directory on an unopened mount.
            let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            guard seen.insert(url.path).inserted else { return nil }
            return FavoriteFolder(url: url)
        }
        if folders.map(\.path) != paths { persist() }
    }

    @discardableResult
    func add(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let normalized = url.standardizedFileURL
        guard !folders.contains(where: { $0.url.path == normalized.path }) else { return false }
        folders.append(FavoriteFolder(url: normalized))
        persist()
        return true
    }

    func remove(_ folder: FavoriteFolder) {
        guard folders.contains(folder) else { return }
        folders.removeAll { $0.id == folder.id }
        persist()
    }

    private func persist() {
        defaults.set(folders.map(\.path), forKey: key)
    }
}
