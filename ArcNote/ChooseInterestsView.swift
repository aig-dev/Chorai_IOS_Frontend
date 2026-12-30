import SwiftUI
import CoreFlow

/// The store remains the only selection owner. Layout never changes a choice.
struct ChooseInterestsView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.cardNavigationOnboardingStore) private var onboardingStore
    @State private var loadedActor: String?
    @State private var showTabBar = false
    @StateObject private var store: InterestSelectionStore
    private let actorID: String?
    private let onSelection: (([String]) -> Void)?
    private let onComplete: (() -> Void)?

    init(onComplete: @escaping () -> Void) {
        _store = StateObject(wrappedValue: AuthManager.shared.registrationInterestStore())
        self.actorID = nil
        self.onSelection = nil
        self.onComplete = onComplete
    }

    init(
        service: any CoreInterestSelectionServing = NetworkCoreInterestSelectionService(),
        actorID: String? = nil,
        onSelection: (([String]) -> Void)? = nil,
        onComplete: (() -> Void)? = nil
    ) {
        _store = StateObject(wrappedValue: InterestSelectionStore(service: service))
        self.actorID = actorID
        self.onSelection = onSelection
        self.onComplete = onComplete
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                AuthEntryHeading(
                    title: "Follow your curiosity",
                    subtitle: dynamicTypeSize.isAccessibilitySize
                        ? "Choose up to \(InterestSelectionStore.maximumSelectionCount) interests."
                        : "Choose up to \(InterestSelectionStore.maximumSelectionCount) things you love. You can skip this."
                )

                if store.phase == .idle || store.phase == .loading {
                    ProgressView("Loading interests…")
                        .frame(maxWidth: .infinity, minHeight: 180)
                } else if let error = loadErrorMessage {
                    VStack(alignment: .leading, spacing: 12) {
                        Label("Couldn’t load interests", systemImage: "wifi.exclamationmark")
                            .font(.headline)
                        Text(error).foregroundStyle(ChoraiTheme.secondaryInk)
                        Button("Retry", action: loadInterests)
                            .buttonStyle(.bordered)
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("interests.retry")
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("interests.load-error")
                } else {
                    InterestPillLayout(spacing: 8) {
                        ForEach(Array(store.options.enumerated()), id: \.element.value) { index, option in
                            Button {
                                store.toggle(option.value)
                            } label: {
                                HStack(spacing: 8) {
                                    Text(option.value)
                                        .multilineTextAlignment(.leading)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Image(systemName: option.isSelected ? "checkmark" : "plus")
                                        .font(.caption.weight(.semibold))
                                        .accessibilityHidden(true)
                                }
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(option.isSelected ? ChoraiTheme.onAccent : ChoraiTheme.ink)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .frame(minWidth: 44, minHeight: 44)
                                .background(option.isSelected ? ChoraiTheme.accent : ChoraiTheme.surface, in: Capsule())
                                .overlay(Capsule().strokeBorder(ChoraiTheme.separator, lineWidth: option.isSelected ? 0 : 1))
                            }
                            .buttonStyle(AuthPressButtonStyle())
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: option.isSelected)
                            .opacity(!option.isSelected && selectionLimitReached ? 0.45 : 1)
                            .disabled(store.isSaving || (!option.isSelected && selectionLimitReached))
                            .accessibilityIdentifier("interests.option.\(index)")
                            .accessibilityValue(option.isSelected ? "selected" : "not selected")
                            .accessibilityAddTraits(option.isSelected ? .isSelected : [])
                        }
                    }
                    .padding(.top, 14)
                }

                if let error = saveErrorMessage {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("interests.save-error")
                }
            }
            .adaptiveContentGutter()
            .padding(.vertical, 20)
        }
        .safeAreaInset(edge: .top) {
            HStack {
                Button("Reset", action: store.reset)
                    .font(.subheadline.weight(.medium))
                    .frame(minWidth: 44, minHeight: 44)
                    .disabled(store.isSaving || store.selectedDomains.isEmpty)
                    .opacity(store.selectedDomains.isEmpty ? 0 : 1)
                    .accessibilityHidden(store.selectedDomains.isEmpty)
                    .accessibilityIdentifier("interests.reset")
                Spacer()
                Button("Skip", action: store.skip)
                    .font(.subheadline.weight(.medium))
                    .frame(minWidth: 44, minHeight: 44)
                    .disabled(store.isSaving)
                    .accessibilityIdentifier("interests.skip")
            }
            .overlay {
                if !dynamicTypeSize.isAccessibilitySize {
                    Text("chorai")
                        .font(.subheadline.weight(.semibold))
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                }
            }
            .adaptiveContentGutter()
            .background(ChoraiTheme.background)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 12) {
                Text(selectionSummary)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(ChoraiTheme.secondaryInk)
                AuthPrimaryButton(
                    title: saveErrorMessage == nil ? "Continue" : "Retry save",
                    isLoading: store.isSaving,
                    enabled: store.canSave,
                    loadingTitle: "Saving interests…",
                    identifier: "interests.next",
                    action: store.save
                )
            }
            .adaptiveContentGutter()
            .padding(.top, 12)
            .padding(.bottom, 12)
            .background(ChoraiTheme.background)
        }
        .authEntryPage()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("screen.interests")
        .toolbar(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden(true)
        .navigationDestination(isPresented: $showTabBar) { TabBarView() }
        .onAppear(perform: loadInterests)
        .onChange(of: store.phase, perform: finishIfNeeded)
    }

    private func finishIfNeeded(_ phase: InterestSelectionPhase) {
        guard phase == .saved || phase == .skipped else { return }
        guard let loadedActor, loadedActor == (actorID ?? AuthManager.shared.currentUser?.id) else { return }
        self.loadedActor = nil
        let domains = phase == .saved ? store.selectedDomains : []
        if let onSelection {
            onSelection(domains)
        } else if actorID == nil, AuthManager.shared.needsInterestSelection {
            onboardingStore?.useRegistrationInterests(domains, actorID: loadedActor)
        }
        if let onComplete { onComplete() } else { showTabBar = true }
    }

    private var selectionLimitReached: Bool {
        store.selectedDomains.count >= InterestSelectionStore.maximumSelectionCount
    }

    private var selectionSummary: String {
        let count = store.selectedDomains.count
        return count == 0 ? "Choose up to \(InterestSelectionStore.maximumSelectionCount)" : "\(count) selected"
    }

    private func loadInterests() {
        loadedActor = actorID ?? AuthManager.shared.currentUser?.id
        if store.phase == .saved || store.phase == .skipped {
            // An in-flight save may have completed while access was reverified.
            DispatchQueue.main.async { finishIfNeeded(store.phase) }
            return
        }
        store.load(actorID: loadedActor ?? "")
    }

    private var loadErrorMessage: String? {
        guard case .failed(.load, let error) = store.phase else { return nil }
        return message(for: error)
    }

    private var saveErrorMessage: String? {
        guard case .failed(.save, let error) = store.phase else { return nil }
        return "Couldn’t save interests. \(message(for: error))"
    }

    private func message(for error: InterestSelectionError) -> String {
        switch error {
        case .invalidActor: return "Your session is missing. Please sign in again."
        case .transport(code: "invalid_selection_response"):
            return "Your choices are still here. Retry to confirm them."
        case .transport: return "Check your connection and try again."
        }
    }
}

private struct InterestPillLayout: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrangement(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = arrangement(width: bounds.width, subviews: subviews).frames
        for (subview, frame) in zip(subviews, frames) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(frame.size)
            )
        }
    }

    private func arrangement(width: CGFloat, subviews: Subviews) -> (frames: [CGRect], size: CGSize) {
        var rows: [[CGSize]] = []
        var row: [CGSize] = []
        var rowWidth: CGFloat = 0

        for subview in subviews {
            let ideal = subview.sizeThatFits(.unspecified)
            let size = ideal.width <= width
                ? ideal
                : subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if !row.isEmpty, rowWidth + spacing + size.width > width {
                rows.append(row)
                row = []
                rowWidth = 0
            }
            rowWidth += (row.isEmpty ? 0 : spacing) + size.width
            row.append(size)
        }
        if !row.isEmpty { rows.append(row) }

        var frames: [CGRect] = []
        var y: CGFloat = 0
        var usedWidth: CGFloat = 0
        for row in rows {
            let rowWidth = row.reduce(0) { $0 + $1.width } + CGFloat(row.count - 1) * spacing
            let rowHeight = row.map(\.height).max() ?? 0
            var x: CGFloat = 0
            for size in row {
                frames.append(CGRect(origin: CGPoint(x: x, y: y + (rowHeight - size.height) / 2), size: size))
                x += size.width + spacing
            }
            usedWidth = max(usedWidth, rowWidth)
            y += rowHeight + spacing
        }

        return (frames, CGSize(width: width.isFinite ? width : usedWidth, height: max(0, y - spacing)))
    }
}
