import SwiftUI

struct AccessibilityPermissionBadge: View {
    @State private var showsRequest = false

    var body: some View {
        Button { showsRequest = true } label: {
            Text("Permission Required".i18n())
                .font(.system(size: 10))
                .padding(.horizontal, 4)
                .padding(.vertical, 3)
                .background(Color.yellow)
                .foregroundColor(.black)
                .clipShape(RoundedRectangle(cornerRadius: 4))
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $showsRequest) {
            AccessibilityPermissionRequestView(isPresented: $showsRequest)
        }
    }
}

struct AccessibilityPermissionRequestView: View {
    @EnvironmentObject var permissionsVM: PermissionsVM

    @Binding var isPresented: Bool
    var explanation = "Accessibility Permission Description".i18n()
    var onSuccess: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading) {
            Text(.init(explanation))
                .lineSpacing(4)

            Text("Accessibility Setup Instructions".i18n())
                .foregroundColor(.secondary)
                .padding(.top, 8)

            HStack {
                Spacer()

                Button("Open Accessibility Preferences") {
                    NSWorkspace.shared.openAccessibilityPreferences()
                }
                .keyboardShortcut(.defaultAction)

                Button("Cancel") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.top)
        }
        .padding()
        .lineLimit(nil)
        .frame(width: 400)
        .onChange(of: permissionsVM.isAccessibilityEnabled, initial: true) { _, enabled in
            whenAccessibilityEnabled(enabled)
        }
    }

    private func whenAccessibilityEnabled(_ enabled: Bool) {
        guard enabled, isPresented else { return }
        onSuccess()
        isPresented = false
    }
}
