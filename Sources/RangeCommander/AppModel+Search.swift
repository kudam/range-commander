import Foundation
import CoreFoundation
import AppKit
import Combine
import Darwin
import SwiftUI
import UniformTypeIdentifiers

extension AppModel {
    func openSearchSheet() {
        guard !active.isRemoteReadOnly else {
            presentError(L10n.string("error.remoteWriteDenied"))
            return
        }
        showSearchSheet = true
    }

    func openSearchResult(_ result: SearchResult) {
        pendingSearchResult = result
        showSearchSheet = false
    }

    func searchSheetDidDismiss() {
        guard let result = pendingSearchResult else { return }
        pendingSearchResult = nil
        let entry = result.entry
        if let member = result.archiveMemberPath {
            active.revealArchiveMember(at: entry.url, memberPath: member)
        } else {
            active.navigate(to: entry.url.deletingLastPathComponent())
            active.selection = [entry.id]
        }
    }
}
