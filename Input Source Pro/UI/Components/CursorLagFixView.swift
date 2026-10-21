import SwiftUI

struct CursorLagFixView: View {
    @EnvironmentObject private var model: CursorLagFixModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Toggle("Cursor Lag Fix".i18n(), isOn: Binding(
                    get: { model.isEnabled },
                    set: { enabled in Task { await model.setEnabled(enabled) } }
                ))
                .toggleStyle(.switch)
                .disabled(model.isBusy || model.status == nil)
                .font(.headline)

                Spacer()

                if model.isBusy {
                    ProgressView().controlSize(.small)
                } else if model.requiresRestart {
                    Label("Cursor Fix Restart Required".i18n(), systemImage: "restart")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Text("Cursor Fix Description".i18n())
                .font(.system(size: 12))
                .foregroundColor(.secondary)

            Text(model.isEnabled && model.status?.hasRestorationSnapshot == false
                 ? "Cursor Fix External Setting".i18n()
                 : "Cursor Fix Restore Description".i18n())
                .font(.system(size: 12))
                .foregroundColor(.secondary)

            if let error = model.errorMessage {
                HStack(alignment: .top) {
                    Text(error)
                        .font(.system(size: 12))
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Cursor Fix Refresh".i18n(), action: model.refresh)
                        .disabled(model.isBusy)
                }
            }
        }
        .padding()
        .onAppear(perform: model.refresh)
    }
}
