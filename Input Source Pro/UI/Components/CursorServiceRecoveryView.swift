import SwiftUI

struct CursorServiceRecoveryView: View {
    @EnvironmentObject private var model: CursorServiceRecoveryModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Cursor Service Recovery Description".i18n())
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Picker("Cursor Service Recovery Mode".i18n(), selection: Binding(
                get: { model.mode },
                set: { model.setMode($0) }
            )) {
                Text("Cursor Service Recovery Off".i18n())
                    .tag(CursorServiceRecoveryPolicy.Mode.off)
                Text("Cursor Service Recovery Observe".i18n())
                    .tag(CursorServiceRecoveryPolicy.Mode.observe)
                Text("Cursor Service Recovery Automatic".i18n())
                    .tag(CursorServiceRecoveryPolicy.Mode.automatic)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .buttonSizing(.flexible)

            if model.mode == .observe {
                Text("Cursor Service Recovery Observation Description".i18n())
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(model.statusText)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)

            if let detailText = model.detailText {
                Text(detailText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let nextRetryAt = model.nextRetryAt {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Cursor Service Recovery Next Check".i18n())
                    Text(nextRetryAt, format: .dateTime.hour().minute().second())
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
            }

            if let lastRecoveryAt = model.lastRecoveryAt {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Cursor Service Recovery Last Recovery".i18n())
                    Text(lastRecoveryAt, format: .dateTime.year().month().day().hour().minute())
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
    }
}
