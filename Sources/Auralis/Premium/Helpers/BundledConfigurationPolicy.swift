import Foundation

/// `major.minor.patch` 的比较。
///
/// 非 private：`SpotifyFeaturesCatalog` 用它给「这一条 flag 在这个 Spotify 版本里有没有」
/// 加门槛 —— 表里收着一条 9.2.6 才有的 flag，9.2.2 上写出去只会得到 `0 match(es)`。
struct SpotifyVersion: Comparable {
    let major: Int
    let minor: Int
    let patch: Int

    init?(_ version: String) {
        let parts = version.split(separator: ".")
        guard parts.count >= 3,
              let major = Int(parts[0]),
              let minor = Int(parts[1]),
              let patch = Int(parts[2]) else {
            return nil
        }

        self.major = major
        self.minor = minor
        self.patch = patch
    }

    static func < (lhs: SpotifyVersion, rhs: SpotifyVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        return lhs.patch < rhs.patch
    }
}

enum BundledConfigurationPolicy {
    /// 9.2.x 回放随包的 9.1.88 快照（100278 字节 / 1096 条 assignment）。
    ///
    /// **服务器回 304 时 App 跑的正是这份配置**（`[HCUS] customize 304 -> replaying the seed`）。
    /// assignment 是服务端下发的，9.2.0 二进制里这 194 个名字仍有 169 个定义着，其余已退役
    /// （改写它们只会打出 `0 match(es)`）。换成 9.2 自己的快照要先把真机 customize body 抓下来，
    /// 见 `Tools/auralis-hookfinder/bnk_from_customize_dump.py`。
    static let resourceName = "resolveconfiguration_9_1_88"
}
