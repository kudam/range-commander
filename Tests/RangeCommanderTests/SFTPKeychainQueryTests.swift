import Foundation
import Security
import XCTest
@testable import RangeCommander

/// Every Keychain call goes to a recording fake; the real Keychain is never used.
@MainActor
final class SFTPKeychainQueryTests: XCTestCase {
    private final class FakeKeychain {
        var calls: [(name: String, query: [String: Any], attributes: [String: Any]?)] = []
        var copyResult: (OSStatus, CFTypeRef?) = (errSecItemNotFound, nil)
        var updateStatus: OSStatus = errSecSuccess
        var addStatus: OSStatus = errSecSuccess
        var deleteStatus: OSStatus = errSecSuccess

        var keychainCalls: KeychainCalls {
            KeychainCalls(
                copyMatching: { self.calls.append(("copyMatching", $0, nil)); return self.copyResult },
                update: { self.calls.append(("update", $0, $1)); return self.updateStatus },
                add: { self.calls.append(("add", $0, nil)); return self.addStatus },
                delete: { self.calls.append(("delete", $0, nil)); return self.deleteStatus }
            )
        }
    }

    private let profileID = UUID(uuidString: "6C1F0E6B-2A4D-4F7C-9D59-0B3E2B8A1C11")!
    private let service = "test.service"

    private func store(_ keychain: FakeKeychain) -> KeychainSFTPProfileSecretStore {
        KeychainSFTPProfileSecretStore(service: service, calls: keychain.keychainCalls)
    }

    /// The identity of one secret: a generic password named by its kind and profile.
    private func assertIdentity(_ query: [String: Any], kind: String, extraKeys: Set<String> = [],
                                file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(query[kSecClass as String] as? String, kSecClassGenericPassword as String, file: file, line: line)
        XCTAssertEqual(query[kSecAttrService as String] as? String, "\(service).\(kind)", file: file, line: line)
        XCTAssertEqual(query[kSecAttrAccount as String] as? String, profileID.uuidString, file: file, line: line)
        let expected = Set([kSecClass, kSecAttrService, kSecAttrAccount].map { $0 as String }).union(extraKeys)
        XCTAssertEqual(Set(query.keys), expected, file: file, line: line)
    }

    func testServiceNameKeepsTheDebugBuildApart() {
        XCTAssertEqual(KeychainSFTPProfileSecretStore.service(bundleIdentifier: "com.milan.RangeCommander"),
                       "com.rangecommander.sftp-profile")
        XCTAssertEqual(KeychainSFTPProfileSecretStore.service(bundleIdentifier: nil), "com.rangecommander.sftp-profile")
        XCTAssertEqual(KeychainSFTPProfileSecretStore.service(bundleIdentifier: "com.milan.RangeCommander.debug"),
                       "com.rangecommander.sftp-profile.debug")
    }

    func testReadAsksForOneItemsDataAndDecodesIt() throws {
        let keychain = FakeKeychain()
        keychain.copyResult = (errSecSuccess, Data("secret".utf8) as CFData)
        XCTAssertEqual(try store(keychain).read("password", profileID: profileID), "secret")
        XCTAssertEqual(keychain.calls.map(\.name), ["copyMatching"])
        let query = keychain.calls[0].query
        assertIdentity(query, kind: "password", extraKeys: [kSecReturnData as String, kSecMatchLimit as String])
        XCTAssertEqual(query[kSecReturnData as String] as? Bool, true)
        XCTAssertEqual(query[kSecMatchLimit as String] as? String, kSecMatchLimitOne as String)
    }

    func testReadOfAMissingSecretIsNil() throws {
        let keychain = FakeKeychain()
        XCTAssertNil(try store(keychain).read("privateKey", profileID: profileID))
        assertIdentity(keychain.calls[0].query, kind: "privateKey",
                       extraKeys: [kSecReturnData as String, kSecMatchLimit as String])
    }

    func testReadFailsForAnotherStatusOrUnreadableData() {
        for result in [(errSecAuthFailed, Data("secret".utf8) as CFData), (errSecSuccess, nil),
                       (errSecSuccess, Data([0xFF, 0xFE]) as CFData)] as [(OSStatus, CFTypeRef?)] {
            let keychain = FakeKeychain()
            keychain.copyResult = result
            XCTAssertThrowsError(try store(keychain).read("password", profileID: profileID), "\(result.0)")
        }
    }

    func testWriteUpdatesAnExistingSecretOnly() throws {
        let keychain = FakeKeychain()
        try store(keychain).write("new", kind: "password", profileID: profileID)
        XCTAssertEqual(keychain.calls.map(\.name), ["update"])
        assertIdentity(keychain.calls[0].query, kind: "password")
        let attributes = try XCTUnwrap(keychain.calls[0].attributes)
        XCTAssertEqual(Set(attributes.keys), [kSecValueData as String])
        XCTAssertEqual(attributes[kSecValueData as String] as? Data, Data("new".utf8))
    }

    func testWriteAddsASecretThatIsNotThereYetForThisDeviceOnly() throws {
        let keychain = FakeKeychain()
        keychain.updateStatus = errSecItemNotFound
        try store(keychain).write("passphrase", kind: "privateKeyPassphrase", profileID: profileID)
        XCTAssertEqual(keychain.calls.map(\.name), ["update", "add"])
        let add = keychain.calls[1].query
        assertIdentity(add, kind: "privateKeyPassphrase", extraKeys: [kSecValueData as String, kSecAttrAccessible as String])
        XCTAssertEqual(add[kSecValueData as String] as? Data, Data("passphrase".utf8))
        XCTAssertEqual(add[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
    }

    func testWriteFailsWithoutAddingAfterAnotherUpdateStatusAndWhenAddFails() {
        let refused = FakeKeychain()
        refused.updateStatus = errSecAuthFailed
        XCTAssertThrowsError(try store(refused).write("new", kind: "password", profileID: profileID))
        XCTAssertEqual(refused.calls.map(\.name), ["update"])

        let failedAdd = FakeKeychain()
        failedAdd.updateStatus = errSecItemNotFound
        failedAdd.addStatus = errSecDuplicateItem
        XCTAssertThrowsError(try store(failedAdd).write("new", kind: "password", profileID: profileID))
        XCTAssertEqual(failedAdd.calls.map(\.name), ["update", "add"])
    }

    func testDeleteNamesOnlyTheSecretAndAcceptsAMissingOne() throws {
        for status in [errSecSuccess, errSecItemNotFound] {
            let keychain = FakeKeychain()
            keychain.deleteStatus = status
            try store(keychain).delete("privateKey", profileID: profileID)
            XCTAssertEqual(keychain.calls.map(\.name), ["delete"])
            assertIdentity(keychain.calls[0].query, kind: "privateKey")
        }
        let refused = FakeKeychain()
        refused.deleteStatus = errSecAuthFailed
        XCTAssertThrowsError(try store(refused).delete("privateKey", profileID: profileID))
    }
}
