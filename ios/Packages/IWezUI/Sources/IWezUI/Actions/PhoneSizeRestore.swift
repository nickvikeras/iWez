import IWezModel

extension HostDirectory {
    /// Restores the desktop size of every pane this app resized to the phone (§10.6): one
    /// `.restorePaneSize` each on a host that is live. The app calls it when it goes to the
    /// background, so the restore goes out before the §4.5 grace-period close. On a host that is
    /// not live the restore waits for it (`PhoneSizeStore.restoreWhenLive`).
    public func restorePhoneSizedPanes() {
        let stores = stores
        stores.phoneSizes.restoreAll(
            isLive: { stores.hosts.isLive($0) },
            commands: { [weak self] in self?.actor(for: $0)?.commands },
            actions: stores.actions)
    }
}
