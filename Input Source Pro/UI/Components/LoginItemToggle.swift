import SwiftUI

struct LoginItemToggle: View {
    @EnvironmentObject private var model: LoginItemModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Toggle("Launch at Login".i18n(), isOn: Binding(
                    get: { model.isRequested },
                    set: { model.setRequested($0) }
                ))
                .labelsHidden()
                .disabled(model.isBusy)
                Text("Launch at Login".i18n())
                Spacer()
            }
            if model.status == .requiresApproval {
                Text("Login Item Approval Required".i18n())
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Open Login Items Settings".i18n(), action: model.openSystemSettings)
            }
            if let error = model.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            }
        }
        .padding()
        .onAppear(perform: model.refresh)
    }
}
