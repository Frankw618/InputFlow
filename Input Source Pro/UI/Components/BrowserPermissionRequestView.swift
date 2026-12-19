import SwiftUI

struct BrowserPermissionRequestView: View {
    @EnvironmentObject var permissionsVM: PermissionsVM
    @EnvironmentObject var preferencesVM: PreferencesVM

    @Binding var isPresented: Bool

    var onSuccess: () -> Void

    var body: some View {
        VStack {
            Text("Permission Required")
                .font(.title)
                .fontWeight(.medium)
                .padding(.vertical, 10)

            VStack(alignment: .leading) {
                Text(.init("Browser Rules Accessibility Permission Description".i18n()))

                Text("Accessibility Setup Instructions".i18n())
                    .foregroundColor(.secondary)
                    .padding(.top, 8)

                HStack {
                    Spacer()

                    if permissionsVM.isAccessibilityEnabled {
                        SwiftUI.Image(systemName: "checkmark.circle.fill")
                            .resizable()
                            .frame(width: 16, height: 16)
                            .foregroundColor(.green)

                        Button("Authorized", action: openAccessibilityPreferences)
                            .disabled(true)
                    } else {
                        Button("Open Accessibility Preferences", action: openAccessibilityPreferences)
                            .keyboardShortcut(.defaultAction)
                    }
                }
                .padding(.top, 5)
            }

            Divider()
                .padding(.vertical, 10)

            HStack {
                Spacer()

                Button("Close", action: close)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .lineLimit(nil)
        .fixedSize(horizontal: false, vertical: true)
        .padding()
        .frame(width: 400)
        .onAppear(perform: onAuthorizeSuccess)
        .onChange(of: permissionsVM.isAccessibilityEnabled) { _ in
            onAuthorizeSuccess()
        }
    }

    func close() {
        isPresented = false
    }

    func openAccessibilityPreferences() {
        NSWorkspace.shared.openAccessibilityPreferences()
    }

    func onAuthorizeSuccess() {
        guard permissionsVM.isAccessibilityEnabled else { return }
        onSuccess()
        close()
    }
}
