import AppKit
import SwiftUI

/// The choices behind the gear, as rows in the popover itself. Not a macOS menu: the popover often opens without the
/// app being active, opening a menu then makes it active, and that closes the menu again at once.
struct GearMenu: View {
    struct Choice: Identifiable {
        var id: String { title }
        let title: String
        let symbol: String
        var isEnabled = true
        let act: @MainActor () -> Void
    }

    let model: AppModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Self.choices(model)) { choice in
                Button {
                    close()
                    choice.act()
                } label: {
                    Label { Text(choice.title) } icon: { Image(systemName: choice.symbol).symbolRenderingMode(.hierarchical).frame(width: 16) }
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(!choice.isEnabled)
            }
        }
        .onExitCommand(perform: close)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Menu")
    }

    @MainActor static func choices(_ model: AppModel) -> [Choice] {
        let mayCheck = !model.checking && (model.mode == .python ? model.dataFolder != nil : model.native?.needsSetup == false)
        return [Choice(title: "Check now", symbol: "arrow.clockwise", isEnabled: mayCheck) { model.checkNow() },
                Choice(title: "Settings", symbol: "slider.horizontal.3") { model.openSettings() },
                Choice(title: "About Lastest.fm", symbol: "info.circle") { model.openAbout() },
                Choice(title: "Quit", symbol: "power") { NSApp.terminate(nil) }]
    }
}
