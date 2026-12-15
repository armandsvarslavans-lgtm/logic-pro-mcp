import MCP
import XCTest
@testable import LogicProMCP

private actor RecordingAXChannel: Channel {
    nonisolated let id: ChannelID = .accessibility
    private(set) var lastCall: (operation: String, params: [String: String])?

    func start() async throws {}
    func stop() async {}

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        lastCall = (operation, params)
        return .success("ok")
    }

    func healthCheck() async -> ChannelHealth { .healthy() }
}

final class RoutingAndArmDispatcherTests: XCTestCase {
    private func router(with channel: RecordingAXChannel) async -> ChannelRouter {
        let router = ChannelRouter()
        await router.register(channel)
        return router
    }

    func testSetInputTurnsANumberIntoLogicsMenuName() async {
        let channel = RecordingAXChannel()
        let result = await MixerDispatcher.handle(
            command: "set_input", params: ["track": .int(3), "input": .int(4)],
            router: await router(with: channel), cache: StateCache()
        )
        XCTAssertFalse(result.isError == true)
        let call = await channel.lastCall
        XCTAssertEqual(call?.operation, "mixer.set_input")
        XCTAssertEqual(call?.params, ["track": "3", "target": "Input 4"])
    }

    func testSetInputAcceptsRangesAndNone() async {
        for (given, expected) in [("1-2", "Input 1-2"), ("none", "No Input")] {
            let channel = RecordingAXChannel()
            _ = await MixerDispatcher.handle(
                command: "set_input", params: ["track": .int(0), "input": .string(given)],
                router: await router(with: channel), cache: StateCache()
            )
            let call = await channel.lastCall
            XCTAssertEqual(call?.params?["target"], expected)
        }
    }

    func testSetInputRejectsAMissingOrAbsurdInputBeforeRouting() async {
        let channel = RecordingAXChannel()
        for params in [["track": Value.int(0)], ["track": .int(0), "input": .int(0)], ["input": .int(1)]] {
            let result = await MixerDispatcher.handle(
                command: "set_input", params: params, router: await router(with: channel), cache: StateCache()
            )
            XCTAssertTrue(result.isError == true, "\(params)")
        }
        let call = await channel.lastCall
        XCTAssertNil(call)
    }

    func testSetOutputPassesTheMenuNameThrough() async {
        let channel = RecordingAXChannel()
        _ = await MixerDispatcher.handle(
            command: "set_output", params: ["track": .int(1), "output": .string("Bus 2")],
            router: await router(with: channel), cache: StateCache()
        )
        let call = await channel.lastCall
        XCTAssertEqual(call?.operation, "mixer.set_output")
        XCTAssertEqual(call?.params, ["track": "1", "target": "Bus 2"])
    }

    func testArmWithIndicesArmsThemTogether() async {
        let channel = RecordingAXChannel()
        let result = await TrackDispatcher.handle(
            command: "arm", params: ["indices": .array([.int(0), .int(1), .int(2)]), "enabled": .bool(true)],
            router: await router(with: channel), cache: StateCache()
        )
        XCTAssertFalse(result.isError == true)
        let call = await channel.lastCall
        XCTAssertEqual(call?.operation, "track.set_arm_many")
        XCTAssertEqual(call?.params, ["indices": "0,1,2", "armed": "true"])
    }

    func testArmWithOneIndexStillArmsOneTrack() async {
        let channel = RecordingAXChannel()
        _ = await TrackDispatcher.handle(
            command: "arm", params: ["index": .int(5), "enabled": .bool(false)],
            router: await router(with: channel), cache: StateCache()
        )
        let call = await channel.lastCall
        XCTAssertEqual(call?.operation, "track.set_arm")
        XCTAssertEqual(call?.params, ["index": "5", "armed": "false"])
    }

    func testMenuPathIsSentAsJSON() async {
        let channel = RecordingAXChannel()
        let result = await NavigateDispatcher.handle(
            command: "menu", params: ["path": .array([.string("Track"), .string("New Audio Track")])],
            router: await router(with: channel), cache: StateCache()
        )
        XCTAssertFalse(result.isError == true)
        let call = await channel.lastCall
        XCTAssertEqual(call?.operation, "nav.menu")
        XCTAssertEqual(call?.params, ["path": "[\"Track\",\"New Audio Track\"]", "list": "false"])
    }

    func testMenuRejectsAnEmptyOrNonTextPath() async {
        let channel = RecordingAXChannel()
        for params in [[:], ["path": Value.array([])], ["path": .array([.int(1)])], ["path": .string("Track")]] {
            let result = await NavigateDispatcher.handle(
                command: "menu", params: params, router: await router(with: channel), cache: StateCache()
            )
            XCTAssertTrue(result.isError == true, "\(params)")
        }
        let call = await channel.lastCall
        XCTAssertNil(call)
    }

    func testAXDumpPassesItsOptions() async {
        let channel = RecordingAXChannel()
        _ = await SystemDispatcher.handle(
            command: "ax_dump", params: ["part": .string("strip"), "track": .int(2), "depth": .int(4)],
            router: await router(with: channel), cache: StateCache()
        )
        let call = await channel.lastCall
        XCTAssertEqual(call?.operation, "system.ax_dump")
        XCTAssertEqual(call?.params, ["part": "strip", "track": "2", "depth": "4"])
    }
}
