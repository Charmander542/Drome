import SwiftUI

struct SettingsAppearanceView: View {
    @AppStorage(LaunchIntroPreference.hapticKey) private var hapticIntro = false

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
                Toggle("Haptic intro", isOn: $hapticIntro)
                    .tint(DromeTheme.accent)
            } header: {
                Text("Launch")
            } footer: {
                Text("Replaces the boot sound with a vibration timed to the same drum hits.")
            }
            .listRowBackground(DromeTheme.elevated)

            Section {
                LabeledContent("Appearance", value: "Dark")
            } footer: {
                Text("Drome is designed for dark Listening Club chrome.")
            }
            .listRowBackground(DromeTheme.elevated)
        }
        .settingsListPage()
        .navigationTitle("Appearance")
    }
}
