import Foundation
import SymBrainCore
import SymDeskCore
import SymMeetCore
import XCTest

/// Compile guard for the one-app merge (module plan A2.1).
///
/// `SymBrainCore`, `SymDeskCore` and `SymMeetCore` are imported together in
/// this file. Every type below is spelled unqualified, so a returning name
/// clash (an unqualified `DoctorReport` or `JSONValue` exported by two of
/// the modules) makes this file fail to compile with an ambiguity error.
final class ModuleLinkageTests: XCTestCase {
    func testFormerlyClashingNamesResolveUnambiguously() {
        // Brain's renamed types.
        let brainReport: BrainDoctorReport? = nil
        let brainJSON = BrainJSONValue.string("brain")

        // Desktop's `DoctorReport` keeps its name; Meet's `JSONValue` too.
        let deskReport: DoctorReport? = nil
        let meetJSON = JSONValue.string("meet")

        XCTAssertNil(brainReport)
        XCTAssertNil(deskReport)
        XCTAssertEqual(brainJSON, BrainJSONValue.string("brain"))
        XCTAssertEqual(meetJSON, JSONValue.string("meet"))
    }
}
