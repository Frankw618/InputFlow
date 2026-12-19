import AppKit
import XCTest
@testable import Input_Source_Pro

@MainActor
final class PopUpButtonPickerTests: XCTestCase {
    func testSelectionOnlyUpdateReusesMenuItemsAndUsesLatestAction() {
        var oldSelections: [String] = []
        var newSelections: [String] = []
        let original = picker(items: ["first", "second"], selected: "first", onSelect: {
            oldSelections.append($0)
        })
        let coordinator = original.makeCoordinator()
        let control = makeControl()
        coordinator.update(control, parent: original)
        let menuItems = control.itemArray

        let updated = picker(items: ["first", "second"], selected: "second", onSelect: {
            newSelections.append($0)
        })
        coordinator.update(control, parent: updated)

        XCTAssertEqual(control.indexOfSelectedItem, 1)
        XCTAssertTrue(control.itemArray[0] === menuItems[0])
        XCTAssertTrue(control.itemArray[1] === menuItems[1])
        coordinator.selectItem(control)
        XCTAssertTrue(oldSelections.isEmpty)
        XCTAssertEqual(newSelections, ["second"])
    }

    func testChangedPresentationIsReflectedEvenWhenItemsAndClosuresAreEqual() {
        var title = "Original"
        var toolTip: String? = "Original tooltip"
        var enabled = true
        var selections: [String] = []
        let parent = PopUpButtonPicker(
            items: ["first"],
            isItemEnabled: { _ in enabled },
            isItemSelected: { _ in true },
            getTitle: { _ in title },
            getToolTip: { _ in toolTip },
            onSelect: { selections.append($0) }
        )
        let coordinator = parent.makeCoordinator()
        let control = makeControl()
        coordinator.update(control, parent: parent)

        title = "Changed"
        coordinator.update(control, parent: parent)
        XCTAssertEqual(control.itemArray[0].title, "Changed")

        toolTip = nil
        coordinator.update(control, parent: parent)
        XCTAssertNil(control.itemArray[0].toolTip)

        enabled = false
        coordinator.update(control, parent: parent)
        XCTAssertFalse(control.itemArray[0].isEnabled)
        coordinator.selectItem(control)
        XCTAssertTrue(selections.isEmpty)
    }

    func testReorderingEqualTitlesUsesTheNewDisplayedValue() {
        var selections: [String] = []
        let original = picker(items: ["first", "second"], selected: "second", title: { _ in "Same" })
        let coordinator = original.makeCoordinator()
        let control = makeControl()
        coordinator.update(control, parent: original)
        let previousFirst = control.itemArray[0]

        let updated = picker(items: ["second", "first"], selected: "second", title: { _ in "Same" }, onSelect: {
            selections.append($0)
        })
        coordinator.update(control, parent: updated)

        XCTAssertEqual(control.numberOfItems, 2)
        XCTAssertEqual(control.indexOfSelectedItem, 0)
        XCTAssertFalse(control.itemArray[0] === previousFirst)
        coordinator.selectItem(control)
        XCTAssertEqual(selections, ["second"])
    }

    func testDisappearingSelectionClearsSelectionWithoutRebuildingUnchangedItems() {
        var selections: [String] = []
        let original = picker(items: ["first", "second"], selected: "second")
        let coordinator = original.makeCoordinator()
        let control = makeControl()
        coordinator.update(control, parent: original)
        let menuItems = control.itemArray

        let updated = picker(items: ["first", "second"], selected: "unavailable", onSelect: {
            selections.append($0)
        })
        coordinator.update(control, parent: updated)

        XCTAssertNil(control.selectedItem)
        XCTAssertEqual(control.indexOfSelectedItem, -1)
        XCTAssertTrue(control.itemArray[0] === menuItems[0])
        XCTAssertTrue(control.itemArray[1] === menuItems[1])
        coordinator.selectItem(control)
        XCTAssertTrue(selections.isEmpty)

        coordinator.update(control, parent: picker(items: [], selected: nil))
        XCTAssertEqual(control.numberOfItems, 0)
        XCTAssertNil(control.selectedItem)
        coordinator.update(control, parent: original)
        XCTAssertEqual(control.numberOfItems, 2)
        XCTAssertEqual(control.indexOfSelectedItem, 1)
    }

    func testInitialMissingSelectionDoesNotDisplayTheAutomaticFirstSelection() {
        let parent = picker(items: ["first", "second"], selected: nil)
        let coordinator = parent.makeCoordinator()
        let control = makeControl()
        coordinator.update(control, parent: parent)

        XCTAssertEqual(control.numberOfItems, 2)
        XCTAssertNil(control.selectedItem)
    }

    private func makeControl() -> NSPopUpButton {
        let control = NSPopUpButton(frame: .zero, pullsDown: false)
        control.autoenablesItems = false
        return control
    }

    private func picker(
        items: [String], selected: String?,
        title: @escaping (String) -> String = { $0 },
        onSelect: @escaping (String) -> Void = { _ in }
    ) -> PopUpButtonPicker<String> {
        PopUpButtonPicker(
            items: items, isItemSelected: { $0 == selected },
            getTitle: title, getToolTip: { _ in nil }, onSelect: onSelect
        )
    }
}
