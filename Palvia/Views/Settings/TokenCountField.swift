import SwiftUI

/// Input rules for settings that count whole tokens. Pasted values can use
/// the grouping shown on the preset buttons, but never round a fraction.
enum TokenCountInput {
    static let outputRange = 256...128_000
    static let minimumThreshold = 1_000

    static func contextBudget(_ text: String) -> Int? {
        guard let count = parse(text), count > 0 else { return nil }
        return count
    }

    static func outputLimit(_ text: String) -> Int? {
        guard let count = parse(text), outputRange.contains(count) else { return nil }
        return count
    }

    static func compressionThreshold(_ text: String) -> Int? {
        guard let count = parse(text), count >= minimumThreshold else { return nil }
        return count
    }

    private static func parse(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: .widthInsensitive, locale: .current)
        let groups = trimmed.split(separator: ",", omittingEmptySubsequences: false)
        if groups.count > 1 {
            guard (1...3).contains(groups[0].count),
                  groups.dropFirst().allSatisfy({ $0.count == 3 }) else { return nil }
        }
        let digits = groups.joined()
        guard digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(digits)
    }
}

struct ModelParameterLabel: View {
    let title: String
    let value: String
    let detail: String?
    let inherited: Bool
    var icon = "chevron.right"

    var body: some View {
        let trailing = HStack(spacing: 6) {
            Text(value)
                .monospacedDigit()
                .foregroundStyle(inherited ? Color.secondary : Color.accentColor)
            Image(systemName: icon)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(title).fixedSize()
                    Spacer(minLength: 6)
                    trailing.fixedSize()
                }
                VStack(alignment: .leading) {
                    Text(title)
                    trailing
                }
            }
            if let detail {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// Each row owns a short-lived draft. Only a valid number or an explicit
/// reset reaches the parent form, even if the sheet is swiped away.
struct TokenCountRow: View {
    enum Kind {
        case input, output, compression

        var title: String {
            switch self {
            case .input: L10n.Provider.inputContextBudget
            case .output: L10n.Provider.outputTokenLimit
            case .compression: L10n.ModelConfig.compressionThreshold
            }
        }

        var presets: [Int] {
            switch self {
            case .input, .compression: [4_000, 8_000, 16_000, 32_000, 64_000, 128_000, 200_000, 500_000, 1_000_000]
            case .output: [512, 1_024, 2_048, 4_096, 8_192, 16_384, 32_768, 65_536, 128_000]
            }
        }

        func parse(_ text: String) -> Int? {
            switch self {
            case .input: TokenCountInput.contextBudget(text)
            case .output: TokenCountInput.outputLimit(text)
            case .compression: TokenCountInput.compressionThreshold(text)
            }
        }

        var guidance: String {
            switch self {
            case .input: L10n.Provider.inputBudgetHint
            case .output: L10n.Provider.outputTokenRange(TokenCountInput.outputRange)
            case .compression: L10n.ModelConfig.minimumThreshold(TokenCountInput.minimumThreshold)
            }
        }
    }

    let kind: Kind
    let value: Int?
    let defaultValue: Int
    var followLabel: String?
    var effectiveValue: Int?
    var note: String?
    let onChange: (Int?) -> Void

    @State private var isEditing = false

    var body: some View {
        let count = effectiveValue ?? value ?? defaultValue
        let inherited = followLabel != nil && value == nil
        let detail = note ?? (inherited ? followLabel : nil)
        Button {
            isEditing = true
        } label: {
            ModelParameterLabel(title: kind.title, value: L10n.Provider.tokenCount(count),
                                detail: detail, inherited: inherited)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(kind.title)
        .accessibilityValue(L10n.Provider.tokenCount(count))
        .accessibilityHint(detail ?? "")
        .sheet(isPresented: $isEditing) {
            TokenCountEditor(kind: kind, value: value, defaultValue: defaultValue, followLabel: followLabel) {
                onChange(followLabel == nil && $0 == defaultValue ? nil : $0)
                isEditing = false
            }
        }
    }
}

private struct TokenCountEditor: View {
    let kind: TokenCountRow.Kind
    let value: Int?
    let defaultValue: Int
    let followLabel: String?
    let apply: (Int?) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        let current = value ?? defaultValue
        let parsed = kind.parse(draft)
        let invalid = !draft.isEmpty && parsed == nil
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    // A placeholder keeps the old number visible without requiring deletion.
                    TextField("", text: $draft, prompt: Text(current.formatted()).foregroundStyle(.secondary))
                        .textFieldStyle(.plain)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.center)
                        .font(.largeTitle.monospacedDigit().weight(.medium))
                        .padding(.horizontal, 44)
                        .focused($focused)
                        .onSubmit { if let parsed { apply(parsed) } }
                        .accessibilityLabel(kind.title)
                        .accessibilityIdentifier(AccessibilityID.Settings.tokenCountField)
                        .overlay(alignment: .trailing) {
                            if !draft.isEmpty {
                                Button {
                                    draft = ""
                                    focused = true
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                        .frame(width: 44, height: 44)
                                }
                                .accessibilityLabel(L10n.Common.clear)
                            }
                        }

                    Text(invalid && kind == .input ? L10n.ModelConfig.minimumThreshold(1) : kind.guidance)
                        .font(.footnote)
                        .foregroundStyle(invalid ? Color.red : .secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    Divider()
                    HStack {
                        Text(L10n.Provider.tokenPresets)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if followLabel != nil || current != defaultValue || kind == .compression {
                            Button {
                                apply(nil)
                            } label: {
                                HStack(spacing: 6) {
                                    Text(followLabel ?? L10n.ModelConfig.resetDefault)
                                    Text(defaultValue.formatted()).monospacedDigit()
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .accessibilityIdentifier(AccessibilityID.Settings.resetTokenCount)
                        }
                    }
                    .font(.subheadline)
                    .frame(minHeight: 44)

                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: typeSize.isAccessibilitySize ? 2 : 3)) {
                        ForEach(kind.presets, id: \.self) { preset in
                            let selected = (draft.isEmpty ? current : parsed) == preset
                            Button {
                                apply(preset)
                            } label: {
                                Text(preset.formatted())
                                    .font(.body.monospacedDigit())
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.7)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .foregroundStyle(selected ? Color.white : .accentColor)
                                    .background(selected ? Color.accentColor : .clear, in: Capsule())
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
            }
            .scrollBounceBehavior(.basedOnSize)
            .navigationTitle(kind.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.Common.cancel) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L10n.Common.done) { if let parsed { apply(parsed) } }
                        .disabled(parsed == nil)
                        .accessibilityIdentifier(AccessibilityID.Settings.applyTokenCount)
                }
            }
            .onAppear { focused = true }
        }
        .presentationDetents(typeSize > .large ? [.large] : [.height(410)])
    }
}
