import AppKit
import SwiftUI

struct PickerItem: Equatable, Identifiable {
    static let mixed = PickerItem(id: "mixed", title: "Mixed", toolTip: nil)
    static let empty = PickerItem(id: "", title: "", toolTip: nil)

    static func unavailableInputSource(_ rawID: String) -> PickerItem {
        PickerItem(id: rawID, title: "Unavailable Input Source".i18n(), toolTip: rawID)
    }

    static func inputSourceSelection(rawID: String?, available: [PickerItem]) -> PickerItem {
        guard let rawID, !rawID.isEmpty else { return .empty }
        return available.first(where: { $0.id == rawID }) ?? .unavailableInputSource(rawID)
    }

    static func includingInputSourceSelection(_ rawID: String?, in items: [PickerItem]) -> [PickerItem] {
        let selected = inputSourceSelection(rawID: rawID, available: items)
        return items.contains(where: { $0.id == selected.id }) ? items : items + [selected]
    }

    let id: String
    let title: String
    let toolTip: String?
}

struct PopUpButtonPicker<Item: Equatable>: NSViewRepresentable {
    final class Coordinator: NSObject {
        var parent: PopUpButtonPicker

        init(parent: PopUpButtonPicker) {
            self.parent = parent
        }

        @IBAction
        func selectItem(_ sender: NSPopUpButton) {
            guard parent.items.indices.contains(sender.indexOfSelectedItem) else { return }
            let item = parent.items[sender.indexOfSelectedItem]
            guard parent.isItemEnabled(item) else { return }
            // Pass the displayed value; callers must not resolve this index
            // against a newly enumerated or reordered system source list.
            parent.onSelect(item)
        }
    }

    let items: [Item]
    var width: CGFloat? = nil
    var isItemEnabled: (Item) -> Bool = { _ in true }
    let isItemSelected: (Item) -> Bool
    let getTitle: (Item) -> String
    let getToolTip: (Item) -> String?
    let onSelect: (Item) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Self.Context) -> NSPopUpButton {
        let popUpButton = NSPopUpButton(frame: .zero, pullsDown: false)
        popUpButton.autoenablesItems = false
        popUpButton.target = context.coordinator
        popUpButton.action = #selector(Coordinator.selectItem(_:))

        if let width = width {
            popUpButton.translatesAutoresizingMaskIntoConstraints = false
            popUpButton.widthAnchor.constraint(equalToConstant: width).isActive = true
        }

        return popUpButton
    }

    func updateNSView(_ popUpButton: NSPopUpButton, context: Self.Context) {
        context.coordinator.parent = self
        popUpButton.removeAllItems()

        for item in items {
            let menuItem = NSMenuItem()

            // in order for this to work, autoenablesItems must be set to false
            menuItem.isEnabled = isItemEnabled(item)
            menuItem.title = getTitle(item)
            menuItem.toolTip = getToolTip(item)

            popUpButton.menu?.addItem(menuItem)
        }

        if let selectedIndex = items.firstIndex(where: isItemSelected) {
            popUpButton.selectItem(at: selectedIndex)
        }
    }
}
