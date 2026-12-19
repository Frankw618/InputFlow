import SwiftUI

struct LoginItemToggle: View {
    @EnvironmentObject private var model: LoginItemModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if model.status != .unavailable {
                    Toggle("Launch at Login".i18n(), isOn: Binding(
                        get: { model.isRequested },
                        set: { model.setRequested($0) }
                    ))
                    .labelsHidden()
                    .disabled(model.isBusy)
                }
                Text("Launch at Login".i18n())
                Spacer()
            }
            if model.status == .unavailable {
                Text(LoginItemModel.unavailableError.localizedDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if model.status == .requiresApproval {
                Text("Login Item Approval Required".i18n())
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Open Login Items Settings".i18n(), action: model.openSystemSettings)
            }
            if model.status != .unavailable, let error = model.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .padding()
        .onAppear(perform: model.refresh)
    }
}
