import SwiftUI

struct BrowserRuleRow: View {
    @EnvironmentObject var preferencesVM: PreferencesVM
    @State private var showModal = false
    
    var isSelected: Bool = false
    
    @ObservedObject var rule: BrowserRule
    let sources: [InputSource]

    let imgSize: CGFloat = 16

    var body: some View {
        HStack {
            Toggle("Rule Enabled".i18n(), isOn: Binding(
                get: { !rule.disabled },
                set: { enabled in
                    if enabled == rule.disabled { preferencesVM.toggleBrowserRule(rule) }
                }
            ))
            .labelsHidden()
            .toggleStyle(.checkbox)
            .help((rule.disabled ? "Enable Rule" : "Disable Rule").i18n())

            Text(rule.value ?? "")
                .foregroundColor(rule.disabled ? .secondary : .primary)
            if rule.disabled {
                Text("Disabled".i18n()).font(.caption).foregroundColor(.secondary)
            }

            Spacer()

            if let keyboardRestoreStrategy = rule.keyboardRestoreStrategy {
                let symbolName = keyboardRestoreStrategy.systemImageName
                let color: Color = {
                    switch symbolName {
                    case "d.circle.fill", "d.square.fill":
                        return isSelected ? .primary.opacity(0.7) : .green
                    case "arrow.uturn.left.circle.fill":
                        return isSelected ? .primary.opacity(0.7) : .blue
                    default:
                        return .primary
                    }
                }()
                Image(systemName: symbolName)
                    .foregroundColor(color)
                    .frame(width: imgSize, height: imgSize)
            }

            if let forcedKeyboard = InputSource.resolvePersistedIdentifier(rule.inputSourceId ?? "", in: sources) {
                SwiftUI.Image(nsImage: forcedKeyboard.icon ?? NSImage())
                    .resizable()
                    .scaledToFit()
                    .frame(width: imgSize, height: imgSize)
                    .opacity(0.7)
            }

            Text(rule.type.name)
                .font(.footnote)
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .foregroundColor(.white)
                .background(Color.accentColor)
                .clipShape(RoundedRectangle(cornerRadius: 2))

            Button("Edit") {
                showModal = true
            }
        }
        .sheet(isPresented: $showModal, content: {
            BrowserRuleEditView(isPresented: $showModal, rule: rule)
        })
    }
}
