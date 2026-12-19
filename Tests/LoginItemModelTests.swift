import XCTest
@testable import Input_Source_Pro

@MainActor
final class LoginItemModelTests: XCTestCase {
    private enum TestError: Error { case registrationFailed }

    func testStartupAndRefreshNeverChangeSystemRegistration() {
        var actual = LoginItemModel.Status.notRegistered
        var changes = 0
        let model = LoginItemModel(readStatus: { actual }, changeRegistration: { _ in changes += 1 }, observeLifecycle: false)
        XCTAssertFalse(model.isEnabled)
        actual = .enabled
        model.refresh()
        XCTAssertTrue(model.isEnabled)
        actual = .notRegistered
        model.refresh()
        XCTAssertFalse(model.isRequested)
        XCTAssertEqual(changes, 0)
    }

    func testUnavailableRegistrationNeverGuessesAnAction() {
        let model = LoginItemModel(readStatus: { .unavailable }, changeRegistration: { _ in
            XCTFail("An unconfirmed registration cannot authorize a change")
        }, observeLifecycle: false)
        XCTAssertThrowsError(try model.setEnabled(true))
        XCTAssertThrowsError(try model.setEnabled(false))
        XCTAssertEqual(model.status, .unavailable)
        XCTAssertFalse(model.isBusy)
    }

    func testRegistrationFailureKeepsActualSystemState() {
        let model = LoginItemModel(readStatus: { .notRegistered }, changeRegistration: { _ in throw TestError.registrationFailed }, observeLifecycle: false)
        XCTAssertThrowsError(try model.setEnabled(true))
        XCTAssertFalse(model.isRequested)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(model.isBusy)
    }

    func testApprovalPendingIsNotReportedAsEnabled() throws {
        var actual = LoginItemModel.Status.notRegistered
        let model = LoginItemModel(readStatus: { actual }, changeRegistration: { enabled in actual = enabled ? .requiresApproval : .notRegistered }, observeLifecycle: false)
        XCTAssertEqual(try model.setEnabled(true), .requiresApproval)
        XCTAssertTrue(model.isRequested)
        XCTAssertFalse(model.isEnabled)
        XCTAssertEqual(try model.setEnabled(false), .notRegistered)
    }

    func testSuccessfulCallWithoutExpectedSystemStateIsFailure() {
        let model = LoginItemModel(readStatus: { .notRegistered }, changeRegistration: { _ in }, observeLifecycle: false)
        XCTAssertThrowsError(try model.setEnabled(true))
        XCTAssertFalse(model.isEnabled)
    }

    func testAlreadyEnabledDoesNotUnregisterAndReregister() throws {
        var changes = 0
        let model = LoginItemModel(readStatus: { .enabled }, changeRegistration: { _ in changes += 1 }, observeLifecycle: false)
        XCTAssertEqual(try model.setEnabled(true), .enabled)
        XCTAssertEqual(changes, 0)
    }
}
