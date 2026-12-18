import XCTest
import NanoCore

@MainActor
final class SaveTests: XCTestCase {
    func testAnEditAndASave() async throws {
        let rig = try await StoreRig(); 
        rig.store.setAmp(.gain, 77, commit: true)
        let ok = await rig.store.save()
        XCTAssertTrue(ok)
        let saved = await rig.pedal.saved.amp[.gain]
        XCTAssertEqual(saved, 77)
        await rig.close()
    }
}
