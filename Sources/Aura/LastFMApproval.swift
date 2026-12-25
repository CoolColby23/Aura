import SwiftUI

/// Where the browser sign-in stands.
enum LastFMApproval: Equatable {
    case idle, waiting
    case failed(String)
}

/// Shows that Aura is waiting for the browser, so there is nothing to press after
/// approving.
struct LastFMApprovalStatus: View {
    static let apiKeyURL = URL(string: "https://www.last.fm/api/account/create")!

    @Environment(AppModel.self) private var model

    var body: some View {
        switch model.lastFMApproval {
        case .idle:
            Text("Approve Aura on the Last.fm page. You don’t need to come back and press anything.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .waiting:
            HStack(spacing: BrandSpacing.sm) {
                ProgressView().controlSize(.small)
                Text("Waiting for you to approve Aura in your browser…")
                    .font(.callout)
                Spacer(minLength: BrandSpacing.sm)
                Button("Cancel") { model.cancelLastFMAuthorization() }
            }
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(BrandColors.error)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
