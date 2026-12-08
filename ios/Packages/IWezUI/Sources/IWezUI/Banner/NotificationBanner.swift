#if canImport(UIKit)
import IWezModel
import SwiftUI

/// The in-app banner (§4.7, §7.8): the oldest queued notification from a pane the user is not
/// viewing. Tapping it opens that pane; it goes away after `visibleFor` or on an upward swipe.
/// Under the app lock's cover (§6.3) it shows nothing and its time does not run: it stays queued
/// and gets its full `visibleFor` once the cover lifts.
struct NotificationBanner: View {
    static let visibleFor: Duration = .seconds(6)

    @Environment(HostDirectory.self) private var directory
    @Environment(AppRouter.self) private var router
    @Environment(\.isCoveredByAppLock) private var isCoveredByAppLock

    var body: some View {
        let alerts = directory.stores.alerts
        if let banner = alerts.current, !isCoveredByAppLock {
            BannerCard(banner: banner, source: source(of: banner.pane))
                .onTapGesture {
                    alerts.dismissAll(for: banner.pane)
                    router.open(pane: banner.pane)
                }
                .gesture(DragGesture(minimumDistance: 12).onEnded { value in
                    if value.translation.height < -12 { alerts.dismiss(banner.id) }
                })
                .accessibilityAddTraits(.isButton)
                .accessibilityHint("Opens the pane")
                .accessibilityAction(named: "Dismiss") { alerts.dismiss(banner.id) }
                .task(id: banner.id) {
                    try? await Task.sleep(for: Self.visibleFor)
                    if !Task.isCancelled { alerts.dismiss(banner.id) }
                }
                .transition(.move(edge: .top).combined(with: .opacity))
                .padding(.horizontal)
        }
    }

    private func source(of pane: PaneRef) -> String {
        let stores = directory.stores
        let location = stores.model.location(of: pane)
        return BoardText.bannerSource(
            hostAlias: stores.hosts.status(of: pane.host)?.alias,
            workspace: location?.workspace.name,
            tab: location?.tab.name
        )
    }
}

private struct BannerCard: View {
    let banner: AlertsStore.Banner
    let source: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: source)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let title = banner.title, !title.isEmpty {
                Text(verbatim: title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
            }
            Text(verbatim: banner.body)
                .font(.subheadline)
                .lineLimit(3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(radius: 8, y: 2)
        .accessibilityElement(children: .combine)
    }
}
#endif
