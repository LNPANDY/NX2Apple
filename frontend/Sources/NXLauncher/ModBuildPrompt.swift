import SwiftUI
import NXCore
import NXModel

package struct ModBuildPrompt: View {
    @EnvironmentObject private var loc: Localizer
    let name: String
    let script: String
    let needs: [String]
    let cancel: () -> Void
    let confirm: () -> Void

    package init(recipe: ModRecipe, cancel: @escaping () -> Void, confirm: @escaping () -> Void) {
        self.init(name: recipe.folder.lastPathComponent, script: recipe.build[0], needs: recipe.needs, cancel: cancel, confirm: confirm)
    }

    package init(name: String, script: String, needs: [String], cancel: @escaping () -> Void, confirm: @escaping () -> Void) {
        self.name = name
        self.script = script
        self.needs = needs
        self.cancel = cancel
        self.confirm = confirm
    }

    package var body: some View {
        LauncherConfirmSheet(title: loc.t("launch.modConfirm"), subtitle: name,
            note: loc.t("launch.modWarning"), cancelTitle: loc.t("saves.cancel"), confirmTitle: loc.t("launch.modRun"),
            scope: "modBuild", cancel: cancel, confirm: confirm) {
            VStack(alignment: .leading, spacing: 8) {
                Text(loc.t("launch.modScript")).font(DS.Font.body)
                Text(verbatim: script).font(.system(.callout, design: .monospaced))
                Divider()
                Text(loc.t("launch.modInputs")).font(DS.Font.body)
                Text(verbatim: needs.joined(separator: "\n")).font(.system(.callout, design: .monospaced))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16).background(DS.Color.surface, in: RoundedRectangle(cornerRadius: 12))
        }
    }
}
