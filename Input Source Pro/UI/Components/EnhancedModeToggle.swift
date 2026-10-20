import SwiftUI

struct EnhancedModeToggle: View {
    @EnvironmentObject var preferencesVM: PreferencesVM
    @EnvironmentObject var permissionsVM: PermissionsVM

    @State private var isShowAccessibilityRequest = false

    var body: some View {
        let isDetectSpotlightLikeAppBinding = Binding(
            get: { preferencesVM.preferences.isEnhancedModeEnabled },
            set: { onNeedDetectSpotlightLikeApp($0) }
        )

        HStack(alignment: .firstTextBaseline) {
            Toggle("Enhanced Mode".i18n(), isOn: isDetectSpotlightLikeAppBinding)
                .labelsHidden()

            VStack(alignment: .leading, spacing: 6) {
                Text("Enhanced Mode".i18n())
                
                Text(.init("Enhanced Mode Description".i18n()))
                    .font(.system(size: 12))
                    .opacity(0.8)

                if preferencesVM.preferences.isEnhancedModeEnabled && !permissionsVM.isAccessibilityEnabled {
                    Text("Permission Required".i18n())
                        .font(.caption)
                        .foregroundColor(.secondary)

                    Button("Open Accessibility Preferences".i18n()) {
                        isShowAccessibilityRequest = true
                    }
                }
            }

            Spacer()
        }
        .padding()
        .sheet(isPresented: $isShowAccessibilityRequest) {
            AccessibilityPermissionRequestView(isPresented: $isShowAccessibilityRequest)
        }
    }

    func onNeedDetectSpotlightLikeApp(_ isDetectSpotlightLikeApp: Bool) {
        preferencesVM.update {
            if isDetectSpotlightLikeApp {
                if permissionsVM.isAccessibilityEnabled {
                    $0.isEnhancedModeEnabled = true
                } else {
                    isShowAccessibilityRequest = true
                }
            } else {
                $0.isEnhancedModeEnabled = false
            }
        }
    }
}
