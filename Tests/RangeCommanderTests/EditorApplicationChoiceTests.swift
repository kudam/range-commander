import Foundation
import UniformTypeIdentifiers
import XCTest
@testable import RangeCommander

final class EditorApplicationChoiceTests: XCTestCase {
    private let textEditor = URL(fileURLWithPath: "/Applications/DefaultTextEditor.app")
    private let fileApplication = URL(fileURLWithPath: "/Applications/DefaultFileApplication.app")

    /// Returns the chosen application and the resolvers that the decision called.
    private func choose(configured: String, type: UTType?, textEditor: URL?, fileApplication: URL?)
        -> (application: URL?, calls: [String]) {
        var calls: [String] = []
        let application = EditorApplicationChoice.application(
            configuredEditorPath: configured, contentType: type,
            defaultTextEditor: { calls.append("text"); return textEditor },
            defaultApplication: { calls.append("file"); return fileApplication }
        )
        return (application, calls)
    }

    func testTextWithoutAConfiguredEditorOpensInTheDefaultTextEditor() {
        for type in [UTType.plainText, .json, .swiftSource, .html] {
            let result = choose(configured: "", type: type, textEditor: textEditor, fileApplication: fileApplication)
            XCTAssertEqual(result.application, textEditor, type.identifier)
            XCTAssertEqual(result.calls, ["text"], type.identifier)
        }
    }

    func testTextOpensInTheConfiguredEditorWithoutAskingTheSystem() {
        let result = choose(configured: "/Applications/My Editor.app", type: .plainText,
                            textEditor: textEditor, fileApplication: fileApplication)
        XCTAssertEqual(result.application, URL(fileURLWithPath: "/Applications/My Editor.app"))
        XCTAssertEqual(result.calls, [])
    }

    func testOtherFilesIgnoreTheConfiguredEditorAndOpenInTheirDefaultApplication() {
        for configured in ["", "/Applications/My Editor.app"] {
            for type in [UTType.png, .pdf, .zip, nil] {
                let result = choose(configured: configured, type: type, textEditor: textEditor, fileApplication: fileApplication)
                XCTAssertEqual(result.application, fileApplication, "\(configured) \(type?.identifier ?? "unknown")")
                XCTAssertEqual(result.calls, ["file"], "\(configured) \(type?.identifier ?? "unknown")")
            }
        }
    }

    func testAMissingDefaultApplicationIsNoChoice() {
        XCTAssertNil(choose(configured: "", type: .plainText, textEditor: nil, fileApplication: fileApplication).application)
        XCTAssertNil(choose(configured: "/Applications/My Editor.app", type: .png, textEditor: textEditor,
                            fileApplication: nil).application)
    }
}
