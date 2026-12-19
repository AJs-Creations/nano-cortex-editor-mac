import XCTest
@testable import NanoCore

/// Which answer may say whether the pedal took a footswitch assignment: a recognisable state that was asked for after it.
/// Answers carry no number, so one from before it can come later (DECISIONS #52).
final class AssignmentAnswerTests: XCTestCase {
    private static func connected() async throws -> (FakePedal, Session) {
        let pedal = FakePedal(), session = Session(transport: pedal); _ = try await session.connect()
        while await session.isBusy { try await Task.sleep(for: .milliseconds(5)) }; return (pedal, session)
    }
    /// `given`: so many questions from before the assignment have been given up; their answers come while the state is asked for,
    /// or never.
    private static func assigned(taken: Bool, given: Int = 1, oldAnswersCome: Bool) async throws -> Result<Int, Error> {
        let (pedal, session) = try await connected(); var h = FakePedal.Hooks(); h.silentAssignment = taken; h.ignoredAssignment = !taken
        h.dropStateReads = !oldAnswersCome; await pedal.setHooks(h); await pedal.setReplyDelay(5400)   // the state is asked for after 5 s without a word
        for _ in 0..<given { do { _ = try await session.requestState(timeout: 0.05); XCTFail("answered") } catch {} }
        h.dropStateReads = false; await pedal.setHooks(h); await pedal.setReplyDelay(700)
        do { return .success(try await session.assignFootswitch(slot: .iib, presetIndex: 12).footswitch[.iib]) } catch { return .failure(error) }
    }
    func testAnAnswerFromBeforeTheAssignmentDoesNotDecide() async throws {
        let old = await FakePedal().state.footswitch[.iib]; XCTAssertNotEqual(old, 12)
        async let a = Self.assigned(taken: true, oldAnswersCome: true), b = Self.assigned(taken: false, oldAnswersCome: true)
        async let c = Self.assigned(taken: true, oldAnswersCome: false), d = Self.assigned(taken: false, oldAnswersCome: false)
        async let e = Self.assigned(taken: true, given: 2, oldAnswersCome: false), f = Self.assigned(taken: false, given: 2, oldAnswersCome: false)
        let (late, lateNot, lost, lostNot) = try await (a, b, c, d), (two, twoNot) = try await (e, f)
        XCTAssertEqual(try late.get(), 12); XCTAssertEqual(try lateNot.get(), old); XCTAssertEqual(try lost.get(), 12, "it names the new preset, so the pedal has it")
        XCTAssertEqual(try lostNot.get(), old, "two answers, both with the old preset, and one at least is from after it")
        XCTAssertEqual(try two.get(), 12); XCTAssertThrowsError(try twoNot.get(), "both answers could be from before")
    }
    /// The type of a state and nothing in it: nothing is taken from it, whoever asked.
    func testAnAnswerThatIsNoStateSaysNothing() async throws {
        let (pedal, session) = try await Self.connected(), before = await session.footswitch, states = States()
        let listening = Task { for await e in session.events { if case .state(let s) = e { await states.add(s) } } }
        let empty = ProtoWriter().int(1, 1).int(FootswitchSlot.iib.stateField, 12).build()
        await pedal.notifyAsPedal(type: 2, body: empty); try await Task.sleep(for: .milliseconds(60))
        let heard = await states.all, after = await session.footswitch; XCTAssertEqual(heard.count, 0); XCTAssertEqual(after, before)
        await pedal.setStateAnswer { _ in empty }
        do { _ = try await session.assignFootswitch(slot: .iib, presetIndex: 12); XCTFail("decided") } catch {}
        let still = await session.footswitch; XCTAssertEqual(still, before); await session.disconnect(); listening.cancel()
    }
    private actor States { var all: [StateDump] = []; func add(_ s: StateDump) { all.append(s) } }
}
