import CoreFlow
import SwiftUI

struct ChoraChatHistorySection: View {
    let humanActorID: String
    let visibility: ChatHistoryVisibilityDependency
    let now: @Sendable () -> Date
    @State private var showsConfirmation = false
    @State private var didClear = false

    var body: some View {
        ChoraSectionSurface(title: "Chat History", identifier: "chora.chat.section", openLayout: true) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Hide earlier messages in all chats on this device. To clear one chat across devices, open that chat.")
                    .font(.subheadline).foregroundColor(ChoraiTheme.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
                Button(role: .destructive) { showsConfirmation = true } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "trash").resizable().aspectRatio(contentMode: .fit).frame(width: 24, height: 24)
                        Text(didClear ? "Chat History Hidden" : "Hide on This Device").font(.body.weight(.medium))
                        Spacer()
                    }
                    .foregroundColor(.red).frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Hide on This Device")
                .accessibilityValue("Hides previous messages on this device")
                .accessibilityIdentifier("chora.chat.clear")
            }
        }
        .alert("Hide on This Device?", isPresented: $showsConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Hide Previous Messages", role: .destructive) {
                visibility.clear(actorID: humanActorID, at: now())
                didClear = true
            }
        } message: {
            Text("Previous messages will be hidden on this device. They are not deleted from Chorai.")
        }
    }
}
