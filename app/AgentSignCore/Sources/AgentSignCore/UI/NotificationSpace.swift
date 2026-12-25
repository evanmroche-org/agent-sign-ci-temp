import Foundation

/// The most height that the card in a notification may take.
///
/// iOS cuts off a higher card at the bottom, where Deny and Approve are. No document names the limit, and
/// the extension cannot read it. On iOS 26.5, with a card of 2000 points, the view, its window and its scene
/// all said 2000, and every safe area was 0. The height at the start has no limit either.
///
/// So the limit is measured, in points of the card, for a screen of this height:
///
///     iOS 26.5, simulator: 514 on 667, 564 on 812, 590 on 844, 601 on 874, 660 on 932, 676 on 956
///     iOS 27.2.1, iPhone 16 Pro: 566 on 874
///
/// The last one comes from two pictures of a cut card, on the lock screen and in Notification Center. The
/// others are banners, and Notification Center on 667 is the same. iOS 27 shows less than iOS 26.5 on the
/// same screen, so a number that only just fits one version can cut the buttons on another.
public enum NotificationSpace {
    /// The smallest measured share is 0.648 (566 of 874). The rest is a margin for the sizes and the versions
    /// that nobody measured: iOS 17 and 18, and iOS 27 on other screens. The rows of the card scroll, so a
    /// limit that is too low costs a few lines. One that is too high costs Deny.
    static let share: CGFloat = 0.6

    /// `screen`: the height of the screen in points.
    public static func height(screen: CGFloat) -> CGFloat { (screen * share).rounded(.down) }
}
