import XCTest
@testable import AOXPlayer

final class PlayerLoadGenerationStateTests: XCTestCase {
    func testAdvancingGenerationInvalidatesPreviousItemCallbacks() {
        var state = PlayerLoadGenerationState()
        let oldGeneration = state.advance()

        let currentGeneration = state.advance()

        XCTAssertFalse(state.accepts(oldGeneration))
        XCTAssertTrue(state.accepts(currentGeneration))
    }

    func testOnlyLatestGenerationIsAcceptedAcrossRepeatedReloads() {
        var state = PlayerLoadGenerationState()
        let generations = (0..<5).map { _ in state.advance() }

        XCTAssertEqual(generations, [1, 2, 3, 4, 5])
        for generation in generations.dropLast() {
            XCTAssertFalse(state.accepts(generation))
        }
        XCTAssertTrue(state.accepts(generations[4]))
    }
}
