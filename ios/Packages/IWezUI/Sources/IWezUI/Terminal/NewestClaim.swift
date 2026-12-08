/// The objects that claimed one role, newest last, held weakly: the pane view a screen's commands
/// act on (`TerminalPaneViewLink`, §7.6).
///
/// SwiftUI may keep an outgoing view on screen through a page transition, or bring back a view
/// whose removal it cancelled (a page back while the page transition still runs) without making a
/// new one. So the role goes to the newest claimant that is still on screen, not simply to the last
/// one that claimed it: once the newer view leaves, the view still on screen has the role again.
struct NewestClaim<Object: AnyObject> {
    private struct Claim {
        weak var object: Object?
    }

    private var claims: [Claim] = []

    /// `object` claims the role: it becomes the newest claimant.
    mutating func claim(_ object: Object) {
        claims.removeAll { $0.object == nil || $0.object === object }
        claims.append(Claim(object: object))
    }

    /// The newest claimant `isOnScreen` accepts; else the newest one still alive.
    func current(isOnScreen: (Object) -> Bool) -> Object? {
        claims.reversed().lazy.compactMap(\.object).first(where: isOnScreen) ?? claims.reversed().lazy.compactMap(\.object).first
    }
}
