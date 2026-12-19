import CoreData
import SwiftUI

@MainActor
class NavigationVM: ObservableObject {
    enum Nav: String, CaseIterable, Identifiable {
        var id: String { rawValue }

        case general = "General"

        case appRules = "App Rules"
        case browserRules = "Browser Rules"

        case troubleshooting = "Troubleshooting"

        static var grouped: [(id: String, title: String, nav: [Nav])] {
            [
                ("general", "", [.general]),
                ("rule", "Rules", [.appRules, .browserRules]),
                ("others", "Others", [.troubleshooting]),
            ]
        }
    }

    let ruleSelection = PreferencesRuleSelection()

    @Published var selection: Nav = .general {
        didSet {
            // Changing pages previously discarded their local selection state.
            // Closing the window keeps the page and its lightweight selections.
            if selection != oldValue { ruleSelection.reset() }
        }
    }
}

@MainActor
final class PreferencesRuleSelection: ObservableObject {
    @Published var applications = Set<AppRule>()
    @Published var browsers = Set<BrowserRule>()
    private var hasInitializedApplications = false

    func prepareApplications(first: AppRule?, in context: NSManagedObjectContext) {
        reconcile(in: context)
        guard !hasInitializedApplications else { return }
        hasInitializedApplications = true
        if applications.isEmpty, let first { applications.insert(first) }
    }

    func reconcile(in context: NSManagedObjectContext) {
        guard !context.hasChanges else { return }
        let validApplications = applications.filter { !$0.isDeleted && $0.managedObjectContext === context }
        let validBrowsers = browsers.filter { !$0.isDeleted && $0.managedObjectContext === context }
        if validApplications != applications { applications = validApplications }
        if validBrowsers != browsers { browsers = validBrowsers }
    }

    func reset() {
        applications.removeAll()
        browsers.removeAll()
        hasInitializedApplications = false
    }
}
