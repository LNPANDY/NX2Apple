import SwiftUI
import NXCore
import NXModel
import NXLauncher

/// Vertical layout for the Cheats sheet body: fills `minHeight` when cards fit by giving surplus height to the
/// priority subview (the cheat switches list), and grows cleanly beyond `minHeight` inside an outer scroll view
/// whenever multiple banners are shown simultaneously so the switch list never collapses below its minimum height.
struct CheatsContentLayout: Layout {
    var minHeight: CGFloat
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 576
        guard !subviews.isEmpty else { return CGSize(width: width, height: max(0, minHeight)) }

        let totalSpacing = spacing * CGFloat(max(0, subviews.count - 1))
        var fixedHeight: CGFloat = 0
        var flexMinHeight: CGFloat = 0

        for subview in subviews {
            if subview.priority > 0 {
                flexMinHeight += subview.sizeThatFits(ProposedViewSize(width: width, height: 0)).height
            } else {
                fixedHeight += subview.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
            }
        }

        let required = fixedHeight + flexMinHeight + totalSpacing
        return CGSize(width: width, height: max(minHeight, required))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let width = bounds.width
        guard !subviews.isEmpty else { return }

        let totalSpacing = spacing * CGFloat(max(0, subviews.count - 1))
        var fixedHeights: [CGFloat] = Array(repeating: 0, count: subviews.count)
        var fixedTotal: CGFloat = 0
        var flexIndices: [Int] = []
        var flexMins: [Int: CGFloat] = [:]

        for (index, subview) in subviews.enumerated() {
            if subview.priority > 0 {
                flexIndices.append(index)
                flexMins[index] = subview.sizeThatFits(ProposedViewSize(width: width, height: 0)).height
            } else {
                let h = subview.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
                fixedHeights[index] = h
                fixedTotal += h
            }
        }

        let remaining = max(0, bounds.height - fixedTotal - totalSpacing)
        let totalFlexMin = flexMins.values.reduce(0, +)
        let extra = max(0, remaining - totalFlexMin)
        let perFlexExtra = flexIndices.isEmpty ? 0 : extra / CGFloat(flexIndices.count)

        var y = bounds.minY
        for (index, subview) in subviews.enumerated() {
            let h: CGFloat
            if let minH = flexMins[index] {
                h = minH + perFlexExtra
            } else {
                h = fixedHeights[index]
            }
            subview.place(at: CGPoint(x: bounds.minX, y: y), proposal: ProposedViewSize(width: width, height: h))
            y += h + spacing
        }
    }
}

extension CheatsView {
    static let switchListMinHeight: CGFloat = 190
    static let otherFilesMaxHeight: CGFloat = 110
    static let otherFileRowHeight: CGFloat = 37

    var otherFiles: [CheatFiles.Found] {
        files.filter { $0.buildID != buildID }
    }

    /// Current build file pinned on top, switches in a protected scrollable region, and other build files
    /// collapsed by default into a compact expandable drawer at the bottom of the card.
    var listCard: some View {
        card {
            if let current {
                fileRow(current)
                DS.Color.separator.frame(height: 1).padding(.leading, DS.Space.m)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(shown.enumerated()), id: \.element.id) { cheatRow($0.element, index: $0.offset) }
                    }
                    .padding(.vertical, 4)
                }
                .frame(minHeight: Self.switchListMinHeight, maxHeight: .infinity)
                .layoutPriority(1)
            } else {
                Text(buildID == nil ? loc.t("cheats.noBuildFile") : String(format: loc.t("cheats.noFileForBuild"), buildID ?? ""))
                    .font(DS.Font.callout)
                    .foregroundStyle(DS.Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if !otherFiles.isEmpty {
                DS.Color.separator.frame(height: 1).padding(.leading, DS.Space.m)
                otherFilesDisclosure
            }
        }
        .layoutPriority(current != nil ? 1 : 0)
    }

    private var otherFilesDisclosure: some View {
        let expandedHeight = min(CGFloat(otherFiles.count) * Self.otherFileRowHeight, Self.otherFilesMaxHeight)
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    otherFilesExpanded.toggle()
                }
            } label: {
                HStack(spacing: DS.Space.xs) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(DS.Color.symbolDefault)
                        .rotationEffect(.degrees(otherFilesExpanded ? 90 : 0))
                        .frame(width: 14)
                        .accessibilityHidden(true)
                    Text(String(format: loc.t("cheats.otherFilesToggle"), otherFiles.count))
                        .font(DS.Font.callout)
                        .foregroundStyle(DS.Color.textSecondary)
                        .lineLimit(1)
                    Spacer(minLength: DS.Space.xs)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(otherFilesExpanded ? "expanded" : "collapsed")
            .padTarget("cheats.otherFiles", scope: "cheats") {
                withAnimation(.easeInOut(duration: 0.16)) {
                    otherFilesExpanded.toggle()
                }
            }

            if otherFilesExpanded {
                DS.Color.separator.frame(height: 1).padding(.leading, DS.Space.m)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(otherFiles.enumerated()), id: \.element.id) { idx, file in
                            if idx > 0 {
                                DS.Color.separator.frame(height: 1).padding(.leading, DS.Space.m)
                            }
                            fileRow(file)
                        }
                    }
                }
                .frame(height: expandedHeight)
                .frame(maxHeight: Self.otherFilesMaxHeight)
            }
        }
    }

    func fileRow(_ file: CheatFiles.Found) -> some View {
        let isCurrent = file.buildID == buildID
        return HStack(spacing: 12) {
            Image(systemName: "doc.text")
                .font(.system(size: 15, weight: .light))
                .foregroundStyle(DS.Color.symbolDefault)
                .frame(width: 26)
            Text(file.buildID + ".txt").font(DS.Font.mono)
            Spacer(minLength: 8)
            DSTag(isCurrent ? loc.t("cheats.thisBuild") : loc.t("cheats.otherBuild"), emphasized: isCurrent)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .opacity(isCurrent ? 1 : 0.6)
        .help(isCurrent ? "" : loc.t("cheats.otherHint"))
    }

    @ViewBuilder func cheatRow(_ cheat: CheatFiles.Cheat, index: Int) -> some View {
        let first = index == 0 || shown[index - 1].section != cheat.section
        if first && !cheat.section.isEmpty {
            Text(cheat.section)
                .font(DS.Font.footnote)
                .foregroundStyle(DS.Color.textSecondary)
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 4)
        }
        switch cheat.kind {
        case .label where cheat.isSectionMarker || cheat.name.hasPrefix("--Section"):
            EmptyView()
        case .label:
            Text(cheat.name)
                .font(DS.Font.callout)
                .foregroundStyle(DS.Color.textSecondary)
                .padding(.horizontal, 18)
                .padding(.vertical, 5)
        case .master:
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: DS.Space.xs) {
                        Text(cheat.name).font(DS.Font.body).lineLimit(2)
                        if !cheat.broken, let combo = cheat.triggerCombo {
                            CheatTriggerKeyPill(combo: combo)
                        }
                    }
                    if cheat.broken {
                        brokenCheatLabel
                    } else if cheat.capability == .unsafeCode {
                        CheatSafetyBlockedBadge(detail: cheat.safetyDetail)
                    } else if cheat.capability == .unbakedCode {
                        CheatSafetyBlockedBadge(detail: cheat.safetyDetail, isUnbakedSkip: true)
                    } else {
                        HStack(spacing: DS.Space.xs) {
                            if cheat.hasFixedAddress || cheat.capability == .fixedHeapWarning {
                                CheatFixedAddressPill()
                            }
                            if cheat.capability != .fixedHeapWarning {
                                CheatCapabilityTag(capability: cheat.capability)
                            }
                        }
                        if cheat.hasFixedAddress || cheat.capability == .fixedHeapWarning {
                            fixedAddressHintLabel
                        }
                    }
                }
                Spacer(minLength: 8)
                if !cheat.broken {
                    Text(loc.t("cheats.alwaysOn")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 6)
        case .cheat:
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: DS.Space.xs) {
                        Text(cheat.name).font(DS.Font.body).lineLimit(2)
                        if !cheat.broken, let combo = cheat.triggerCombo {
                            CheatTriggerKeyPill(combo: combo)
                        }
                    }
                    if cheat.broken {
                        brokenCheatLabel
                    } else if cheat.once {
                        Text(loc.t("cheats.once")).font(DS.Font.callout).foregroundStyle(DS.Color.textSecondary)
                    } else if cheat.capability == .unsafeCode {
                        CheatSafetyBlockedBadge(detail: cheat.safetyDetail)
                    } else if cheat.capability == .unbakedCode {
                        CheatSafetyBlockedBadge(detail: cheat.safetyDetail, isUnbakedSkip: true)
                    } else {
                        HStack(spacing: DS.Space.xs) {
                            if cheat.hasFixedAddress || cheat.capability == .fixedHeapWarning {
                                CheatFixedAddressPill()
                            }
                            if cheat.capability != .fixedHeapWarning {
                                CheatCapabilityTag(capability: cheat.capability)
                            }
                        }
                        if cheat.hasFixedAddress || cheat.capability == .fixedHeapWarning {
                            fixedAddressHintLabel
                        }
                    }
                }
                Spacer(minLength: 8)
                if cheat.switchable {
                    Toggle("", isOn: Binding(get: { on.contains(cheat.key) }, set: { set(cheat, $0) }))
                        .toggleStyle(CheatSwitchStyle())
                        .labelsHidden()
                        .accessibilityLabel(cheat.name)
                        .padTarget("cheats.row.\(cheat.key)", scope: "cheats") { set(cheat, !on.contains(cheat.key)) }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 5)
        }
    }

    private var brokenCheatLabel: some View {
        Label(loc.t("cheats.broken"), systemImage: "exclamationmark.triangle.fill")
            .font(DS.Font.callout)
            .foregroundStyle(DS.Color.textSecondary)
            .labelStyle(CheatWarningLabel())
    }

    private var fixedAddressHintLabel: some View {
        Text(loc.t("cheats.fixedAddressHint"))
            .font(DS.Font.footnote)
            .foregroundStyle(DS.Color.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// A cheat that may not work: the warning symbol in its colour, the text in the row's secondary style.
private struct CheatWarningLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Space.xxs) {
            configuration.icon
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(DS.Color.statusWarning)
                .accessibilityHidden(true)
            configuration.title
        }
    }
}
