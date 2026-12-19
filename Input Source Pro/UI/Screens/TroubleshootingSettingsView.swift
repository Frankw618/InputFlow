import SwiftUI

struct TroubleshootingSettingsView: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                SettingsSection(title: "Cursor Service Recovery") {
                    CursorServiceRecoveryView()
                }

                SettingsSection(title: "") {
                    CursorLagFixView()
                }
            }
            .padding()
        }
        .background(NSColor.background1.color)
    }
}
