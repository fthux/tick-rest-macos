import AppKit
import XCTest
import TickRestCore
@testable import TickRestApp

@MainActor
final class WarningDeliveryTests: XCTestCase {
    private final class FakeSystem {
        var delivery: ((Error?) -> Void)?

        var access: SystemAccess {
            var value = SystemAccess.live
            value.notificationsAvailable = true
            value.notificationStatus = { $0(.authorized) }
            value.installNotificationDelegate = { _ in }
            value.addNotification = { _, completion in self.delivery = completion }
            value.loginStatus = { .notRegistered }
            value.registerLogin = {}
            value.unregisterLogin = {}
            value.openLoginSettings = {}
            return value
        }
    }

    private func flushMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func makeModel(_ fake: FakeSystem) -> AppController {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("warning-delivery-\(UUID())")
        return AppController(store: DataStore(url: directory.appendingPathComponent("state.json")), systemAccess: fake.access)
    }

    func testLateDeliveryFailureDoesNotShowAHiddenWarning() async {
        let fake = FakeSystem()
        let model = makeModel(fake)
        await flushMainQueue()
        var presented: [BreakKind] = []
        let coordinator = WindowCoordinator(model: model) { presented.append($0) }

        coordinator.apply([.warning(.short)])
        let completion = fake.delivery
        XCTAssertNotNil(completion)
        coordinator.apply([.hide])
        completion?(NSError(domain: "notification", code: 1))
        await flushMainQueue()

        XCTAssertTrue(presented.isEmpty)
    }

    func testCurrentDeliveryFailureShowsWarningFallback() async {
        let fake = FakeSystem()
        let model = makeModel(fake)
        await flushMainQueue()
        var presented: [BreakKind] = []
        let coordinator = WindowCoordinator(model: model) { presented.append($0) }

        coordinator.apply([.warning(.long)])
        fake.delivery?(NSError(domain: "notification", code: 1))
        await flushMainQueue()

        XCTAssertEqual(presented, [.long])
    }
}
