import Foundation
import SwiftUI

// tier: molecules — a grouped container styled by tokens only

struct InputGroupMoleculeView: View {
    let props: AnyCodable
    let onEvent: (String, AnyCodable?) -> Void
    @Environment(\.almadarTheme) private var theme

    @ViewBuilder
    private func addon(_ key: String) -> some View {
        if let node = props.dictValue?[key] {
            AtomSlot(node, variant: "small", onEvent: onEvent)
                .padding(.horizontal, theme.density.spacing.space3)
                .frame(maxHeight: .infinity)
                .background(theme.color.muted)
                .overlay(Rectangle().stroke(theme.color.border, lineWidth: theme.geometry.borderStandard))
        }
    }

    var body: some View {
        var values = props.dictValue ?? [:]
        for key in ["leftAddon", "rightAddon", "suggestions", "suggestionEvent", "suggestionsPlacement"] { values.removeValue(forKey: key) }
        for key in ["action", "onChange"] where !props.string(key).isEmpty { values[key] = .string(props.string(key)) }
        let onTop = props.string("suggestionsPlacement") == "top"
        return VStack(alignment: .leading, spacing: theme.density.spacing.space1) {
            if onTop { suggestionList }
            HStack(alignment: .bottom, spacing: theme.density.spacing.space0) {
                addon("leftAddon")
                InputRenderer(props: .dict(values), modifier: nil, onEvent: onEvent)
                addon("rightAddon")
            }
            if !onTop { suggestionList }
        }
        .frame(maxWidth: .infinity)
    }

    private var suggestions: [[String: AnyCodable]] {
        (props.dictValue?["suggestions"]?.arrayValue ?? []).compactMap { row in
            guard let fields = row.dictValue, !row.string("value").isEmpty, !row.string("label").isEmpty else { return nil }
            return fields
        }
    }

    @ViewBuilder
    private var suggestionList: some View {
        let rows = suggestions
        let event = props.string("suggestionEvent")
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: theme.density.spacing.space0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, fields in
                    let row = AnyCodable.dict(fields)
                    VStack(alignment: .leading, spacing: theme.density.spacing.space0) {
                        HStack {
                            Text(row.string("label")).font(AtomKit.font(theme, "sm", .medium)).lineLimit(1)
                            Spacer()
                            if !row.string("badge").isEmpty { Text(row.string("badge")).font(AtomKit.font(theme, "xs", .regular)).foregroundColor(theme.color.mutedForeground) }
                        }
                        if !row.string("description").isEmpty { Text(row.string("description")).font(AtomKit.font(theme, "xs", .regular)).foregroundColor(theme.color.mutedForeground).lineLimit(1) }
                    }
                    .padding(.horizontal, theme.density.spacing.space3)
                    .padding(.vertical, theme.density.spacing.space2)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if !event.isEmpty { onEvent(event, eventEnvelope(props, payload: .dict(["value": .string(row.string("value")), "label": .string(row.string("label"))]))) }
                    }
                }
            }
            .background(theme.color.card)
            .overlay(Rectangle().stroke(theme.color.border, lineWidth: theme.geometry.borderStandard))
        }
    }
}

@ViewBuilder
func InputGroupRenderer(
    props: AnyCodable,
    modifier: AnyView?,
    onEvent: @escaping (String, AnyCodable?) -> Void
) -> AnyView {
    AnyView(InputGroupMoleculeView(props: props, onEvent: onEvent))
}
