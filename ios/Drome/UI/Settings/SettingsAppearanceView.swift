import SwiftUI

struct SettingsAppearanceView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        List {
            Section {
                AccentColourPicker()
            } header: {
                Text("Accent")
            } footer: {
                Text("Accent colours buttons, tabs, and highlights. Amber is Drome’s default.")
            }
            .listRowBackground(DromeTheme.elevated)

            Section {
                if dynamicTypeSize.isAccessibilitySize {
                    HStack(alignment: .firstTextBaseline) {
                        AccessibilityFittingLabel(text: "Appearance", font: .body)
                        Spacer(minLength: 12)
                        Text("Dark")
                            .foregroundStyle(DromeTheme.muted)
                    }
                } else {
                    LabeledContent("Appearance", value: "Dark")
                }
            } footer: {
                Text("Drome is designed for dark Listening Club chrome.")
            }
            .listRowBackground(DromeTheme.elevated)
        }
        .settingsListPage()
        .navigationTitle("Appearance")
    }
}
