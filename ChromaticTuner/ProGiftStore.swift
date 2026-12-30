import CloudKit
import Foundation
#if targetEnvironment(simulator)
import MachO
#endif
import TunerCore

actor ProGiftStore {
    enum StoreError: Error {
        case signedOut, accountUnavailable, invalidClaim
    }

    // Names from the schema already deployed to Production; the field holds a beetle ID.
    private static let recordType = "ProAccessoryClaim"
    private static let field = "accessoryID"
    private var checkedAccount: CKRecord.ID?

    func fetch(originalID: UInt64) async throws -> Beetle? {
        try await withAccount(originalID: originalID) { database, id in
            do {
                return try Self.choice(in: await database.record(for: id))
            } catch let error as CKError where error.code == .unknownItem {
                return nil
            }
        }
    }

    func claim(_ beetle: Beetle, originalID: UInt64) async throws -> Beetle {
        try await withAccount(originalID: originalID, expectedAccount: checkedAccount) { database, id in
            // A new record has no change tag, so a competing save cannot replace the winner.
            let record = CKRecord(recordType: Self.recordType, recordID: id)
            record[Self.field] = beetle.rawValue
            do {
                let result = try await database.modifyRecords(
                    saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: false
                )
                guard let saved = result.saveResults[id] else { throw StoreError.invalidClaim }
                return try Self.choice(in: saved.get())
            } catch let error as CKError {
                let failure = error.partialErrorsByItemID?[id] ?? error
                guard (failure as? CKError)?.code == .serverRecordChanged else { throw failure }
                return try Self.choice(in: await database.record(for: id))
            }
        }
    }

    private static func choice(in record: CKRecord) throws -> Beetle {
        guard record.recordType == recordType,
              let value = record[field] as? String,
              let beetle = Beetle(rawValue: value), beetle != .classic else { throw StoreError.invalidClaim }
        return beetle
    }

    private func withAccount<Value>(
        originalID: UInt64,
        expectedAccount: CKRecord.ID? = nil,
        operation: (CKDatabase, CKRecord.ID) async throws -> Value
    ) async throws -> Value {
        guard let container = Self.container else { throw StoreError.accountUnavailable }
        switch try await container.accountStatus() {
        case .available: break
        case .noAccount: throw StoreError.signedOut
        default: throw StoreError.accountUnavailable
        }
        let account = try await container.userRecordID()
        if let expectedAccount, account != expectedAccount { throw StoreError.accountUnavailable }
        try Task.checkCancellation()
        // Early 1.1 TestFlight builds stored an included hat under "pro-<id>".
        let id = CKRecord.ID(recordName: "pro-beetle-\(originalID)")
        let value = try await operation(container.privateCloudDatabase, id)
        guard try await container.userRecordID() == account else { throw StoreError.accountUnavailable }
        try Task.checkCancellation()
        checkedAccount = account
        return value
    }

    private static let container: CKContainer? = {
        guard let bundleID = Bundle.main.bundleIdentifier else { return nil }
        let identifier = "iCloud.\(bundleID)"
        #if targetEnvironment(simulator)
        // CKContainer raises an Objective-C exception without entitlements. Read the
        // simulator's actual linked entitlements, not the project's signing settings.
        var size: UInt = 0
        guard let image = _dyld_get_image_header(0),
              let bytes = getsectiondata(UnsafeRawPointer(image).assumingMemoryBound(to: mach_header_64.self),
                                         "__TEXT", "__entitlements", &size) else { return nil }
        let data = Data(bytesNoCopy: bytes, count: Int(size), deallocator: .none)
        guard let entitlements = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let services = entitlements["com.apple.developer.icloud-services"] as? [String],
              services.contains("CloudKit"),
              let containers = entitlements["com.apple.developer.icloud-container-identifiers"] as? [String],
              containers.contains(identifier) else { return nil }
        #endif
        return CKContainer(identifier: identifier)
    }()
}
