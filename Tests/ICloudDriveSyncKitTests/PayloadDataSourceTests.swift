import XCTest
import Foundation
@testable import ICloudDriveSyncKit

@MainActor
final class PayloadDataSourceTests: XCTestCase {
    private var tempDir: TempDirectory!

    override func setUp() {
        super.setUp()
        tempDir = TempDirectory()
    }

    override func tearDown() {
        tempDir = nil
        super.tearDown()
    }

    func testPayloadDataSourcePersistsRawDataForBridgeHosts() throws {
        let metadata = ICloudDriveHostSchemaMetadata(dataSchemaVersion: 2, appVersion: "1.1", appBuild: "7")
        let source = try makeSource()
        try source.replaceData(
            manifest: Data("manifest".utf8),
            items: [
                "a": Data("A".utf8),
                "folder/b": Data("B".utf8)
            ],
            modifiedAt: ["a": Date(timeIntervalSince1970: 1_800_000_001)],
            hostSchemaMetadata: metadata
        )

        let relaunched = try makeSource()
        let payload = try relaunched.currentPayload()

        XCTAssertTrue(relaunched.hasLocalData())
        XCTAssertEqual(relaunched.allDataItemIDs(), ["a", "folder/b"])
        XCTAssertEqual(payload.manifest, Data("manifest".utf8))
        XCTAssertEqual(payload.items["a"], Data("A".utf8))
        XCTAssertEqual(payload.items["folder/b"], Data("B".utf8))
        XCTAssertEqual(payload.hostSchemaMetadata, metadata)
        XCTAssertEqual(payload.modifiedAt["a"], Date(timeIntervalSince1970: 1_800_000_001))
        XCTAssertNotNil(payload.modifiedAt["folder/b"], "items without explicit timestamps get a usable default")
    }

    func testIncrementalExportReturnsOnlyRequestedExistingItems() throws {
        let source = try makeSource()
        try source.replaceData(
            manifest: Data("manifest".utf8),
            items: [
                "a": Data("A".utf8),
                "b": Data("B".utf8)
            ],
            modifiedAt: [
                "a": Date(timeIntervalSince1970: 1),
                "b": Date(timeIntervalSince1970: 2)
            ]
        )

        let export = source.exportData(changedItemIDs: ["b", "missing"], deletedItemIDs: [])

        XCTAssertEqual(export.manifest, Data("manifest".utf8))
        XCTAssertEqual(export.items, ["b": Data("B".utf8)])
        XCTAssertEqual(export.modifiedAt, ["b": Date(timeIntervalSince1970: 2)])
    }

    func testApplyRestoredDataStoresPayloadAndCallsBridgeCallback() throws {
        let metadata = ICloudDriveHostSchemaMetadata(dataSchemaVersion: 3, appVersion: "2.0")
        let source = try makeSource()
        var validatedMetadata: ICloudDriveHostSchemaMetadata?
        var callbackPayload: ICloudDriveSyncPayload?
        source.restoredHostSchemaValidator = { metadata in
            validatedMetadata = metadata
        }
        source.onDataRestored = { payload in
            callbackPayload = payload
        }

        try source.validateRestoredHostSchemaMetadata(metadata)
        try source.applyRestoredData(
            manifest: Data("cloud-manifest".utf8),
            items: ["cloud": Data("cloud-item".utf8)]
        )

        let payload = try source.currentPayload()
        XCTAssertEqual(validatedMetadata, metadata)
        XCTAssertEqual(callbackPayload, payload)
        XCTAssertEqual(payload.manifest, Data("cloud-manifest".utf8))
        XCTAssertEqual(payload.items, ["cloud": Data("cloud-item".utf8)])
        XCTAssertEqual(payload.hostSchemaMetadata, metadata)
    }

    func testPreferencesPersistAndRestoreCallbackFires() throws {
        let source = try makeSource()
        var restoredPreferences: Data?
        source.onPreferencesRestored = { data in
            restoredPreferences = data
        }

        try source.replacePreferences(Data("local-prefs".utf8))
        XCTAssertEqual(try makeSource().currentPreferences(), Data("local-prefs".utf8))

        try source.applyRestoredPreferences(Data("cloud-prefs".utf8))

        XCTAssertEqual(restoredPreferences, Data("cloud-prefs".utf8))
        XCTAssertEqual(try makeSource().currentPreferences(), Data("cloud-prefs".utf8))
    }

    func testPayloadDataSourceWorksWithEngineManualSync() async throws {
        let tempCloud = TempDirectory()
        let store = InMemoryCloudStore()
        let backupURL = tempCloud.url.appendingPathComponent("Backup.json")
        let source = try makeSource()
        try source.replaceData(
            manifest: Data("manifest".utf8),
            items: ["a": Data("A".utf8)],
            modifiedAt: ["a": Date(timeIntervalSince1970: 1)]
        )
        try source.replacePreferences(Data("prefs".utf8))
        let engine = makeEngine(source: source, backupURL: backupURL, store: store)

        await engine.syncManually()

        let files = await store.allFiles()
        XCTAssertNotNil(files[backupURL])
        XCTAssertEqual(files[backupURL.deletingLastPathComponent().appendingPathComponent("Manifest.json")], Data("manifest".utf8))
        XCTAssertEqual(files[backupURL.deletingLastPathComponent().appendingPathComponent("Preferences.json")], Data("prefs".utf8))
        XCTAssertEqual(
            files[ICloudDriveFileIO.itemURL(
                for: "a",
                in: backupURL.deletingLastPathComponent().appendingPathComponent("Items", isDirectory: true)
            )],
            Data("A".utf8)
        )
        XCTAssertTrue(engine.syncOutcome.isSuccess)
    }

    func testManualSyncRequeuesCloudItemsMissingFromCurrentEnvelopeRoster() async throws {
        let tempCloud = TempDirectory()
        let store = InMemoryCloudStore()
        let backupURL = tempCloud.url.appendingPathComponent("Backup.json")
        let itemsURL = backupURL.deletingLastPathComponent().appendingPathComponent("Items", isDirectory: true)
        let itemAURL = ICloudDriveFileIO.itemURL(for: "a", in: itemsURL)
        let itemBURL = ICloudDriveFileIO.itemURL(for: "b", in: itemsURL)
        let source = try makeSource()
        try source.replaceData(
            manifest: Data("manifest".utf8),
            items: [
                "a": Data("A".utf8),
                "b": Data("B".utf8)
            ],
            modifiedAt: [
                "a": Date(timeIntervalSince1970: 1),
                "b": Date(timeIntervalSince1970: 2)
            ]
        )
        let engine = makeEngine(source: source, backupURL: backupURL, store: store)

        await engine.syncManually()
        let firstWriteCount = await store.writeCallCount()

        try FileManager.default.createDirectory(at: itemAURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: itemAURL)

        await engine.syncManually()

        let secondWrites = Array(await store.writtenURLs().dropFirst(firstWriteCount))
        XCTAssertFalse(secondWrites.contains(itemAURL), "existing cloud items should not be re-uploaded when there is no pending local edit")
        XCTAssertTrue(secondWrites.contains(itemBURL), "missing cloud items listed by the local data source should be re-uploaded to repair partial backups")
    }

    func testSuccessfulExportClearsAManifestOnlyDataChange() async throws {
        let tempCloud = TempDirectory()
        let store = InMemoryCloudStore()
        let backupURL = tempCloud.url.appendingPathComponent("Backup.json")
        let source = try makeSource()
        try source.replaceData(manifest: Data("manifest".utf8), items: ["a": Data("A".utf8)])
        let engine = makeEngine(source: source, backupURL: backupURL, store: store)

        engine.notifyDataChanged()
        XCTAssertTrue(engine.hasPendingChanges)

        await engine.syncManually()

        XCTAssertTrue(engine.syncOutcome.isSuccess)
        XCTAssertFalse(engine.hasPendingChanges)
    }

    func testExportIsHeldBackWhileTheDataSourceSaysNotReady() async throws {
        let tempCloud = TempDirectory()
        let store = InMemoryCloudStore()
        let backupURL = tempCloud.url.appendingPathComponent("Backup.json")
        let source = try makeSource()
        try source.replaceData(manifest: Data("manifest".utf8), items: ["a": Data("A".utf8)])
        let gated = GatedDataSource(wrapping: source)
        let engine = makeEngine(source: source, backupURL: backupURL, store: store)
        engine.dataSource = gated
        engine.notifyDataChanged(changedItemIDs: ["a"])

        gated.isReady = false
        await engine.syncManually()

        let blockedWriteCount = await store.writeCallCount()
        XCTAssertEqual(blockedWriteCount, 0)
        XCTAssertEqual(engine.syncOutcome, .warning(.exportNotReady))
        XCTAssertTrue(engine.hasPendingChanges)

        gated.isReady = true
        await engine.syncManually()

        let writeCount = await store.writeCallCount()
        XCTAssertGreaterThan(writeCount, 0)
        XCTAssertTrue(engine.syncOutcome.isSuccess)
        XCTAssertFalse(engine.hasPendingChanges)
    }

    func testAutoSyncModeComesBackAfterAnUnrestoredBackupIsResolved() async throws {
        let tempCloud = TempDirectory()
        let store = InMemoryCloudStore()
        let backupURL = tempCloud.url.appendingPathComponent("Backup.json")
        let source = try makeSource()
        try source.replaceData(manifest: Data("manifest".utf8), items: ["a": Data("A".utf8)])
        let engine = makeEngine(source: source, backupURL: backupURL, store: store)
        engine.selectAutoSyncMode(.always)

        // A backup that's there but can't be downloaded.
        try Data().write(to: backupURL)
        await store.setDownloadFailure(backupURL, error: TestFailure.notFound)
        await engine.restoreManually()

        XCTAssertTrue(engine.hasUnrestoredBackup)
        XCTAssertEqual(engine.autoSyncMode, .off)

        await engine.syncManually()

        XCTAssertFalse(engine.hasUnrestoredBackup)
        XCTAssertEqual(engine.autoSyncMode, .always)
    }

    func testCheckForExistingBackupSeesANotYetDownloadedPlaceholder() async throws {
        let tempCloud = TempDirectory()
        let store = InMemoryCloudStore()
        let backupURL = tempCloud.url.appendingPathComponent("Backup.json")
        let engine = makeEngine(source: try makeSource(), backupURL: backupURL, store: store)

        let before = await engine.checkForExistingBackup()
        XCTAssertEqual(before, .absent)

        try Data().write(to: ICloudDriveFileIO.placeholderURL(for: backupURL))

        XCTAssertTrue(ICloudDriveFileIO.ubiquitousItemExists(at: backupURL))
        let after = await engine.checkForExistingBackup()
        XCTAssertEqual(after, .exists)
    }

    private func makeSource() throws -> ICloudDriveSyncPayloadDataSource {
        try ICloudDriveSyncPayloadDataSource(storageDirectory: tempDir.url.appendingPathComponent("Payload", isDirectory: true))
    }

    private func makeEngine(
        source: ICloudDriveSyncPayloadDataSource,
        backupURL: URL,
        store: InMemoryCloudStore
    ) -> ICloudDriveSyncEngine {
        let config = ICloudDriveSyncConfig(
            appName: "Payload Tests",
            backupFileName: "Backup.json",
            manifestFileName: "Manifest.json",
            itemsDirectoryName: "Items",
            preferencesFileName: "Preferences.json",
            defaultAutoSyncMode: .off,
            userDefaultsKeyPrefix: "payloadDataSource_",
            minimumInitialRestoreOverlayDuration: 0
        )
        let engine = ICloudDriveSyncEngine(
            config: config,
            userDefaults: UserDefaults(suiteName: "PayloadDataSourceTests.\(UUID().uuidString)")!,
            backupEnvelopeURL: { backupURL },
            ioPrimitives: store.ioPrimitives
        )
        engine.dataSource = source
        return engine
    }
}

/// Forwards everything to a real data source, with a switch for
/// `canExportData()`.
private final class GatedDataSource: ICloudDriveSyncDataSource {
    private let wrapped: ICloudDriveSyncPayloadDataSource
    var isReady = true

    init(wrapping wrapped: ICloudDriveSyncPayloadDataSource) {
        self.wrapped = wrapped
    }

    func canExportData() -> Bool { isReady }
    func hasLocalData() -> Bool { wrapped.hasLocalData() }
    func allDataItemIDs() -> Set<String> { wrapped.allDataItemIDs() }
    func exportData(
        changedItemIDs: Set<String>?,
        deletedItemIDs: Set<String>
    ) -> (manifest: Data, items: [String: Data], modifiedAt: [String: Date]) {
        wrapped.exportData(changedItemIDs: changedItemIDs, deletedItemIDs: deletedItemIDs)
    }
    func hostSchemaMetadata() -> ICloudDriveHostSchemaMetadata? { wrapped.hostSchemaMetadata() }
    func validateRestoredHostSchemaMetadata(_ metadata: ICloudDriveHostSchemaMetadata?) throws {
        try wrapped.validateRestoredHostSchemaMetadata(metadata)
    }
    func applyRestoredData(manifest: Data, items: [String: Data]) throws {
        try wrapped.applyRestoredData(manifest: manifest, items: items)
    }
    func exportPreferences() -> Data { wrapped.exportPreferences() }
    func applyRestoredPreferences(_ data: Data) throws { try wrapped.applyRestoredPreferences(data) }
}
