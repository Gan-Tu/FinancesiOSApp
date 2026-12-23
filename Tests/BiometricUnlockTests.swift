import XCTest
@testable import FinancesClone

@MainActor
final class BiometricUnlockTests: XCTestCase {
    private var folder: URL!
    private var defaults: UserDefaults!
    private var suite = ""
    override func setUp() async throws {
        try await super.setUp()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        suite = "BiometricUnlockTests-" + UUID().uuidString
        defaults = UserDefaults(suiteName: suite)
    }
    override func tearDown() async throws {
        await MobileLedgerStore.drainPersistenceQueueForTesting()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
        try await super.tearDown()
    }
    private func lockedStore() -> MobileLedgerStore {
        var dependencies = CloudKitSyncDependencies.live
        dependencies.automaticTriggersEnabled = false
        let store = MobileLedgerStore(supportDirectory: folder, initialData: DemoData.fixture(), cloudKitSyncDependencies: dependencies)
        store.setPasswordLock(password: "synthetic-password", confirmation: "synthetic-password")
        store.lockApp()
        return store
    }

    func testUnlocksOnlyAfterTheUserEnabledItAndTheSystemVerifiedThem() async throws {
        let store = lockedStore()
        var enrollment = Data([1]), prompts = 0, declines = false
        let authenticator = BiometricUnlock.Authenticator(name: { "Face ID" }, authenticate: { _ in
            prompts += 1
            if declines { throw BiometricUnlock.Failure.canceled }
            return enrollment
        })
        let biometrics = BiometricUnlock(defaults: defaults, authenticator: authenticator)
        try await biometrics.unlock(store)
        XCTAssertTrue(store.requiresUnlock); XCTAssertEqual(prompts, 0, "Off until the user turns it on")
        try await biometrics.enable()
        declines = true
        do { try await biometrics.unlock(store); XCTFail("A declined prompt must not unlock") } catch {}
        XCTAssertTrue(store.requiresUnlock); XCTAssertTrue(biometrics.isEnabled)
        declines = false
        let relaunched = BiometricUnlock(defaults: defaults, authenticator: authenticator)
        try await relaunched.unlock(store)
        XCTAssertFalse(store.requiresUnlock)
        store.lockApp()
        enrollment = Data([2])
        do { try await relaunched.unlock(store); XCTFail("A new face or finger needs the password first") }
        catch { XCTAssertEqual(error as? BiometricUnlock.Failure, .enrollmentChanged) }
        XCTAssertTrue(store.requiresUnlock); XCTAssertFalse(relaunched.isEnabled)
        store.unlock(password: "synthetic-password")
        XCTAssertFalse(store.requiresUnlock)
        XCTAssertFalse(BiometricUnlock(defaults: defaults, authenticator: authenticator).isEnabled)
    }

    func testAnotherActiveWindowKeepsTheSessionUnlocked() {
        let store = lockedStore()
        store.unlock(password: "synthetic-password")
        let first = UUID(), second = UUID()
        store.setSceneActive(true, sceneID: first); store.setSceneActive(true, sceneID: second)
        store.setSceneActive(false, sceneID: first)
        store.lockAfterLeaving()
        XCTAssertFalse(store.requiresUnlock)
        store.setSceneActive(false, sceneID: second)
        store.lockAfterLeaving()
        XCTAssertTrue(store.requiresUnlock)
    }
}
