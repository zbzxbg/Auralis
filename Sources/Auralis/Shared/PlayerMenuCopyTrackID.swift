import Foundation
import UIKit

/// 「复制 Spotify 歌曲 ID」：听歌页右上角 `⋯` 菜单表尾的一行（与歌词偏移、歌词来源、
/// 变速变调并列），不动 Spotify 自己的菜单行。
///
/// 只对真正的 Spotify 曲目出现：URI 必须是 `spotify:track:<22 位 base62>`。播客单集、
/// 本地文件和其它 URI 没有可复制的歌曲 ID，菜单里不挂这一行。
enum PlayerMenuCopyTrackID {

    static let rowAccessibilityIdentifier = "auralis-player-menu-copy-track-id"
    static let headerAccessibilityIdentifier = "auralis-player-menu-custom-rows-header"
    static let footerAccessibilityIdentifier = "auralis-player-menu-custom-rows-footer"

    /// 把所有自加行放进一个 `tableHeaderView`，排在 Spotify 自己的行上面。
    /// 表头已被别的东西占用时返回 false，由调用方退回表尾那一组。
    static func installAsTableHeader(_ rows: [UIView], in table: UITableView, width: CGFloat) -> Bool {
        let rowHeight = AMControl.rowHeight
        let container: UIView
        if let existing = table.tableHeaderView {
            guard existing.accessibilityIdentifier == headerAccessibilityIdentifier else { return false }
            existing.subviews.forEach { $0.removeFromSuperview() }
            container = existing
        } else {
            container = UIView(frame: CGRect(x: 0, y: 0, width: max(width, 1), height: rowHeight * CGFloat(rows.count)))
            container.accessibilityIdentifier = headerAccessibilityIdentifier
            container.backgroundColor = .clear
            table.tableHeaderView = container
        }
        container.frame = CGRect(
            x: container.frame.origin.x,
            y: container.frame.origin.y,
            width: max(width, 1),
            height: rowHeight * CGFloat(rows.count)
        )
        for (index, row) in rows.enumerated() {
            row.frame = CGRect(x: 0, y: rowHeight * CGFloat(index), width: max(width, 1), height: rowHeight)
            row.autoresizingMask = [.flexibleWidth]
            container.addSubview(row)
        }
        table.tableHeaderView = container
        return true
    }

    /// 当前曲目的 22 位 Spotify 歌曲 ID；不是 Spotify 曲目或读不到时返回 nil。
    ///
    /// `SPTURL` 是手写的 `@objc protocol`，声明里没有 `absoluteString`，只能运行期取；
    /// 取不到整条 URI 时退回 `spt_trackIdentifier()`（曲目上是裸 id，播客等地是整条 URI，
    /// 下面的长度与字符校验会把它们挡掉）。
    static func currentTrackID() -> String? {
        guard let track = auralisCurrentTrack() else { return nil }
        if let uri = uriString(of: track) {
            let prefix = "spotify:track:"
            guard uri.hasPrefix(prefix) else { return nil }
            return validID(String(uri.dropFirst(prefix.count)))
        }
        return validID(track.URI().spt_trackIdentifier())
    }

    private static func uriString(of track: SPTPlayerTrack) -> String? {
        let object: AnyObject = track.URI() as AnyObject
        if let url = object as? URL { return url.absoluteString }
        if let string = object as? String { return string }
        guard let nsObject = object as? NSObject,
              nsObject.responds(to: Selector("absoluteString")) else { return nil }
        return nsObject.perform(Selector("absoluteString"))?.takeUnretainedValue() as? String
    }

    private static func validID(_ raw: String) -> String? {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard id.count == 22 else { return nil }
        let base62 = id.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
        }
        return base62 ? id : nil
    }

    /// 与菜单里其它自加行同高、同左边距；标题下面用等宽小字显示完整 ID，点一下直接复制。
    static func makeRow(id: String, width: CGFloat, menu: UIViewController) -> UIView {
        let rowHeight = AMControl.rowHeight
        let row = UIControl(frame: CGRect(x: 0, y: 0, width: max(width, 1), height: rowHeight))
        row.autoresizingMask = [.flexibleWidth]
        row.accessibilityIdentifier = rowAccessibilityIdentifier
        row.isAccessibilityElement = true
        row.accessibilityTraits = .button
        row.accessibilityLabel = "player_menu_copy_id".localized
        row.accessibilityValue = id

        let icon = UIImageView(image: UIImage(systemName: "doc.on.doc"))
        icon.tintColor = .secondaryLabel
        icon.contentMode = .scaleAspectFit
        icon.frame = CGRect(x: 20, y: (rowHeight - 22) / 2, width: 22, height: 22)
        row.addSubview(icon)

        let textX: CGFloat = 54
        let title = UILabel()
        title.text = "player_menu_copy_id".localized
        title.font = .systemFont(ofSize: 17)
        title.textColor = .label
        title.frame = CGRect(x: textX, y: 8, width: max(width - textX - 20, 1), height: 22)
        title.autoresizingMask = [.flexibleWidth]
        title.isUserInteractionEnabled = false
        row.addSubview(title)

        let detail = UILabel()
        detail.text = id
        detail.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        detail.textColor = .secondaryLabel
        detail.frame = CGRect(x: textX, y: 30, width: max(width - textX - 20, 1), height: 16)
        detail.autoresizingMask = [.flexibleWidth]
        detail.isUserInteractionEnabled = false
        row.addSubview(detail)

        row.addAction(UIAction { [weak menu] _ in
            copy(id: id, dismissing: menu)
        }, for: .touchUpInside)
        return row
    }

    /// 写入剪贴板（纯 ID，不带链接），收起菜单后在窗口顶部给一条短暂提示。
    private static func copy(id: String, dismissing menu: UIViewController?) {
        UIPasteboard.general.string = id
        HapticFeedback.tap()
        writeDebugLog("[PlayerMenu] copied Spotify track ID \(id)")
        let message = String(format: "player_menu_copy_id_copied".localized, id)
        var top: UIViewController? = menu
        while let parent = top?.parent { top = parent }
        let present = {
            SponsorBlockToast.shared.show(message: message, actions: [], duration: 2.0)
        }
        if let top, top.presentingViewController != nil {
            top.dismiss(animated: true) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    present()
                }
            }
        } else {
            present()
        }
    }
}
