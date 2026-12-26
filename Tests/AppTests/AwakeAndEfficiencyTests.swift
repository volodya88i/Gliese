import AppKit
import Core
import XCTest

/// No power assertion is taken and no process is touched: both are replaced.
@MainActor
final class AwakeAndEfficiencyTests: XCTestCase {
    func testARefusedKeepAwakeSaysSo() {
        let awake = KeepAwake(take: { _, _ in nil })
        awake.start(for: nil, keepsDisplayOn: false)
        XCTAssertNil(awake.session)
        XCTAssertNotNil(awake.error)
        awake.stop()
        XCTAssertNil(awake.error)
    }

    private let app = EfficiencyModel.App(path: "/Apps/Example.app", name: "Example")

    private func placement(refusing refused: Set<pid_t>) async -> EfficiencyModel.Placement? {
        let path = app.path
        let model = EfficiencyModel(defaults: MemoryDefaults(), find: { _ in [path: [1, 2]] }, move: { _, pid in !refused.contains(pid) }, front: { nil })
        model.add(app)
        for _ in 0..<100 where model.placements[path] == nil { try? await Task.sleep(for: .milliseconds(10)) }
        let result = model.placements[path]
        model.releaseAll()
        return result
    }

    func testThePageDoesNotClaimWhatCouldNotBeMoved() async {
        let all = await placement(refusing: [])
        let some = await placement(refusing: [2])
        let none = await placement(refusing: [1, 2])
        XCTAssertEqual(all, .confined)
        XCTAssertEqual(some, .partly)
        XCTAssertEqual(none, .refused)
    }

    /// The processes of the example app, which of them are confined, and the process in front.
    private final class FakeMac: @unchecked Sendable {
        private let lock = NSLock()
        private var running: Set<pid_t>
        @MainActor var confined: Set<pid_t> = []
        @MainActor var front: pid_t?

        init(running: Set<pid_t>) { self.running = running }

        var pids: Set<pid_t> {
            get { lock.withLock { running } }
            set { lock.withLock { running = newValue } }
        }
    }

    private func model(on mac: FakeMac) -> EfficiencyModel {
        let path = app.path
        return EfficiencyModel(
            defaults: MemoryDefaults(),
            find: { $0.contains(path) ? [path: mac.pids] : [:] },
            move: { confine, pid in
                if confine { mac.confined.insert(pid) } else { mac.confined.remove(pid) }
                return true
            },
            front: { mac.front }
        )
    }

    /// What macOS says when another app comes to the front.
    private func bringToFront(_ pid: pid_t?, on mac: FakeMac) {
        mac.front = pid
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
    }

    private func wait(until condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    func testOnlyAnAppInTheBackgroundIsConfined() async {
        let mac = FakeMac(running: [10, 11])
        mac.front = 10
        let model = model(on: mac)
        model.add(app)
        await wait { model.placements[app.path] != nil }
        XCTAssertEqual(model.placements[app.path], .active)
        XCTAssertEqual(mac.confined, [], "the app in front keeps all cores")

        bringToFront(99, on: mac)
        await wait { model.placements[app.path] == .confined }
        XCTAssertEqual(mac.confined, [10, 11])

        // Started by a confined process, so it begins confined.
        mac.pids = [10, 11, 12]
        mac.confined.insert(12)
        bringToFront(10, on: mac)
        await wait { model.placements[app.path] == .active }
        XCTAssertEqual(mac.confined, [], "coming back frees the helpers too")

        bringToFront(99, on: mac)
        await wait { model.placements[app.path] == .confined }
        XCTAssertEqual(mac.confined, [10, 11, 12], "and leaving again confines all of them again")

        model.releaseAll()
        XCTAssertEqual(mac.confined, [])
    }

    func testAWindowOfAHelperCountsAsTheAppInFront() async {
        let mac = FakeMac(running: [10, 11])
        mac.front = 11
        let model = model(on: mac)
        model.add(app)
        await wait { model.placements[app.path] != nil }
        XCTAssertEqual(model.placements[app.path], .active)
        XCTAssertEqual(mac.confined, [])
        model.releaseAll()
    }

    func testAnAppTakenOffTheListStaysFree() async {
        let mac = FakeMac(running: [10])
        let model = model(on: mac)
        model.add(app)
        await wait { model.placements[app.path] == .confined }
        model.remove(app)
        XCTAssertEqual(mac.confined, [])
        bringToFront(99, on: mac)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(mac.confined, [])
        XCTAssertNil(model.placements[app.path])
    }
}
