import AppKit
import SwiftUI

struct PickerItem: Equatable, Identifiable {
    static let mixed = PickerItem(id: "mixed", title: "Mixed".i18n(), toolTip: nil)
    static let empty = PickerItem(id: "", title: "", toolTip: nil)

    @MainActor
    static func sourceChoices(_ sources: [InputSource]) -> [PickerItem] {
        [.empty] + sources.map {
            PickerItem(id: $0.persistentIdentifier, title: $0.name, toolTip: $0.persistentIdentifier)
        }
    }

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
    @MainActor
    final class Coordinator: NSObject {
        private struct RenderedItem: Equatable {
            let item: Item
            let title: String
            let toolTip: String?
            let isEnabled: Bool
        }

        var parent: PopUpButtonPicker
        private var renderedItems: [RenderedItem]?

        init(parent: PopUpButtonPicker) {
            self.parent = parent
        }

        func update(_ popUpButton: NSPopUpButton, parent: PopUpButtonPicker) {
            self.parent = parent
            let nextItems = parent.items.map {
                RenderedItem(item: $0, title: parent.getTitle($0),
                             toolTip: parent.getToolTip($0), isEnabled: parent.isItemEnabled($0))
            }
            // Item identity/order matters even when two entries share a title.
            // Presentation closures may also change while the items stay equal.
            if renderedItems != nextItems {
                popUpButton.removeAllItems()
                for item in nextItems {
                    let menuItem = NSMenuItem()
                    menuItem.isEnabled = item.isEnabled
                    menuItem.title = item.title
                    menuItem.toolTip = item.toolTip
                    popUpButton.menu?.addItem(menuItem)
                }
                renderedItems = nextItems
            }

            if let selectedIndex = parent.items.firstIndex(where: parent.isItemSelected) {
                if popUpButton.indexOfSelectedItem != selectedIndex {
                    popUpButton.selectItem(at: selectedIndex)
                }
            } else {
                // Do not leave a previously selected (or automatically selected
                // first) item visible after the bound selection disappears.
                popUpButton.select(nil)
            }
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
        context.coordinator.update(popUpButton, parent: self)
    }
}
