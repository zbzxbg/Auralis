import UIKit

/// 重设计层的共用数值：颜色、圆角、控件尺寸、动效时长、取色底参数。
///
/// ## 为什么单独一层
///
/// 这些数原来散在各页的 metrics enum 里：同一个概念（圆角 8、圆形控件 44、交叉淡入 0.35）
/// 每页各写一份，改一个全局决定要翻十几个文件，而且读代码时判断不了两个不同的值是
/// "有意分档"还是"抄串了"。这一层给出唯一出处：
///
/// · 页面只引用 token，不再写裸数字；
/// · 确实要分两档的（专辑页与听歌页的取色底起点）在这里是两个**具名**常量，不是两个
///   同名的裸值；
/// · 只属于某一页的光学微调（封面化开比例、标题缩进、行间避让）留在那一页的 metrics，
///   不进这里。
///
/// 值与迁移前逐字相同：这一层先只建立出处，不改观感。哪些值应当合并、哪些应当保留两档，
/// 动它们要真机比对。
///
/// 纪律：只放**跨页共用**的值。单页参数、Spotify 版面的观测值（行高 49、cell 标识符）
/// 不进来 —— 前者留在页面的 metrics，后者标成观测常量。
enum AMRadius {

    /// Home 小方框的封面圆角。
    static let tile: CGFloat = 4

    /// 列表行缩略图的圆角。
    static let thumb: CGFloat = 6

    /// 专辑 / 歌单 / 队列封面的圆角。
    static let cover: CGFloat = 8

    /// 全尺寸播放页封面的圆角（pw 的 `SGRRadiusArtwork`）。
    static let artwork: CGFloat = 12
}

enum AMControl {

    /// 圆形控件的直径：页头的 `⋯`、歌词页的开关、队列的按钮。
    static let side: CGFloat = 44

    /// 最小点击区。与 `side` 同值（Apple HIG 的 44pt），但语义是"手指要够得着"，
    /// 不是"画出来多大" —— 两者将来可以各自变化。
    static let hitTarget: CGFloat = 44

    /// 列表 / 菜单的行高：速度面板、歌词偏移行、队列的按钮行。
    static let rowHeight: CGFloat = 56
}

enum AMGlass {

    /// 迷你条玻璃胶囊的高度。
    static let capsuleHeight: CGFloat = 60

    /// 玻璃描边的宽度与不透明度（浅色玻璃的"边缘高光"）。
    static let edgeWidth: CGFloat = 0.75
    static let edgeAlpha: CGFloat = 0.22

    /// 玻璃胶囊里内容两侧的留白（标签栏与迷你条共用）。
    static let sideInset: CGFloat = 8
}

enum AMMotion {

    /// 换歌时封面与取色底的交叉淡入。
    static let crossfade: TimeInterval = 0.35

    /// 歌词页收起 / 展开的位移。
    static let move: TimeInterval = 0.45

    /// 听歌页控件行的四档显隐。
    static let layout: TimeInterval = 0.38
    static let dismiss: TimeInterval = 0.28
    static let fadeIn: TimeInterval = 0.24
    static let fadeOut: TimeInterval = 0.18

    /// 取色底换色的淡入。
    static let backdrop: TimeInterval = 0.8

    /// 歌词跟随自动滚动的 spring 阻尼。
    static let damping: CGFloat = 0.85
}

enum AMField {

    /// 取色底开始转黑的起点，占窗口高度的比例。
    ///
    /// 两档是两种页面：实体页（专辑 / 歌单 / 艺人）从 55% 起，听歌页从 50% 起。
    /// 是否应当合并成一档要真机比对。
    static let blackFromPage: CGFloat = 0.55
    static let blackFromPlayer: CGFloat = 0.50

    /// 取色底到底时是纯黑。
    static let blackTo: CGFloat = 1

    /// 字段色的饱和度上限：压住封面颜色的艳度，保证白字读得清。
    static let saturationCap: CGFloat = 0.55

    /// 模糊底上盖多少压暗过的主色（0 = 只看模糊图，1 = 只用纯色）。
    static let backdropTint: CGFloat = 0.45

    /// 听歌页底部那层可读性黑纱的不透明度。
    static let scrim: CGFloat = 0.92
}

enum AMInk {

    /// 图标与次要文字的白色档。
    static let bright: UIColor = UIColor(white: 1, alpha: 0.92)

    /// 进度条：已播段 / 未播段。
    static let played: UIColor = UIColor(white: 1, alpha: 0.95)
    static let rest: UIColor = UIColor(white: 1, alpha: 0.30)

    /// 列表发丝线的不透明度。
    static let hairlineAlpha: CGFloat = 0.12

    /// 禁用态的不透明度。
    static let disabledAlpha: CGFloat = 0.35
}

/// 流体环境光的配方。页面上看到的不是一个色块，而是几层低饱和、慢速漂移的封面颜色。
enum AMFluid {

    /// 三层模糊封面的旋转周期（秒）。互质一些，叠在一起不会周期性对齐。
    static let periodA: CFTimeInterval = 120
    static let periodB: CFTimeInterval = 74
    static let periodC: CFTimeInterval = 96

    /// 每层在屏幕上的外扩比例：旋转时边缘不能露出直边。
    static let overscan: CGFloat = 0.34

    /// 三层的中心偏移（相对宽高的比例）：让红和青各占画面一侧。
    static let offsetA = CGPoint(x: -0.18, y: -0.12)
    static let offsetB = CGPoint(x: 0.22, y: 0.06)
    static let offsetC = CGPoint(x: -0.04, y: 0.28)

    /// 三层的静止不透明度。低饱和来自叠层后盖的暗纱，而不是把封面漂白。
    static let alphaA: CGFloat = 0.48
    static let alphaB: CGFloat = 0.42
    static let alphaC: CGFloat = 0.36

    /// 色彩场的亮度上限：深色是底，白字才是主角。
    static let topShadeAlpha: CGFloat = 0.10
    static let midShadeAlpha: CGFloat = 0.18
    static let boostMidAlpha: CGFloat = 0.30
    static let bottomShadeAlpha: CGFloat = 0.78
    static let bottomShadeStart: CGFloat = 0.46

    /// 音频驱动：低频把副本整体推大一点，高频只提亮光晕，不闪屏。
    static let bassScale: CGFloat = 0.035
    static let trebleBloom: CGFloat = 0.30
    static let bloomRest: CGFloat = 0.12

    /// 模糊半径（相对缩小后的 56pt 图）。
    static let blurRadius: CGFloat = 10
    static let sampleSide: CGFloat = 56
    static let artworkSaturation: CGFloat = 1.12
    static let artworkContrast: CGFloat = 1.04
    static let artworkBrightness: CGFloat = 0.02

    /// 光晕的静止不透明度与直径。
    static let glowAlpha: CGFloat = 0.72
    static let glowExtent: CGFloat = 0.86
}

/// 暗玻璃的厚度档：底下的列表越亮，需要压得越实。
enum AMGlassDepthTokens {
    static let deepBackingAlpha: CGFloat = 0.58
    static let regularBackingAlpha: CGFloat = 0.34
    static let clearBackingAlpha: CGFloat = 0.18
    static let backingBlurRadius: CGFloat = 22
    static let rimWidth: CGFloat = 0.8
    static let rimTopAlpha: CGFloat = 0.30
    static let rimBottomAlpha: CGFloat = 0.08
    static let innerShadowAlpha: CGFloat = 0.32
    static let innerShadowRadius: CGFloat = 14
    static let fallbackMaterialAlpha: CGFloat = 0.94
}

/// Lyric stage: the focused line stays at its fitted size while neighbours step down.
/// Keeping the focused scale at or below one means no row is enlarged after layout,
/// so neither leading nor trailing (right-hand duet) rows can grow past their column.
enum AMLyricsStage {
    static let focusScale: CGFloat = 1.0
    static let secondScale: CGFloat = 0.97
    static let midScale: CGFloat = 0.945
    static let farScale: CGFloat = 0.93
    static let typeLift: Double = 1.06
    static let supplementalLift: Double = 1.02
    /// Focused rows above this base size receive the editorial type lift; the small preview stays compact.
    static let liftedTypeMinimumBaseSize: CGFloat = 24
    /// A focused line is allowed to shrink slightly to stay on one visual line instead of overflowing.
    static let singleLineFitFloor: CGFloat = 0.88
    static let focusOpacity: Double = 1.0
    static let nearOpacity: Double = 0.54
    static let farOpacity: Double = 0.28
    static let deepestOpacity: Double = 0.16
    static let nearBlur: Double = 1.2
    static let farBlur: Double = 3.4
    static let deepestBlur: Double = 5.6
    static let creditOpacity: Double = 0.26
    static let orbSide: CGFloat = 46
    static let orbBlurRadius: CGFloat = 18
    static let orbFillAlpha: CGFloat = 0.30
    static let orbRimAlpha: CGFloat = 0.32
}

/// 首页再设计层的尺寸与材质。
enum AMHomeEditorial {
    static let heroHeight: CGFloat = 218
    static let heroGap: CGFloat = 18
    static let heroHalo: CGFloat = 110
    static let heroCornerRadius: CGFloat = 24
    static let heroPadding: CGFloat = 16
    static let heroArtSide: CGFloat = 178
    /// Shared outer radius for Home glass surfaces: the hero and shortcut tiles match.
    static let tileCornerRadius: CGFloat = 24
    /// Nested artwork inside a shortcut tile uses a visibly smaller radius than its surface.
    static let tileCoverRadius: CGFloat = 12
    /// Nested artwork inside the hero uses the next step of the same radius scale.
    static let secondaryArtCornerRadius: CGFloat = 16
    static let tileRimAlpha: CGFloat = 0.24
    static let tileGlassAlpha: CGFloat = 0.42
    static let tileBlurRadius: CGFloat = 20
    static let ambientHeight: CGFloat = 410
    static let ambientTopAlpha: CGFloat = 0.88
    static let ambientMidAlpha: CGFloat = 0.45
    static let sectionTitleSize: CGFloat = 21
    static let calmTitleFloor: CGFloat = 22
    static let calmTitleCeiling: CGFloat = 34
    static let headerDimAlpha: CGFloat = 0.82
}

/// 运行时动效曲线与触感参数。
enum AMRefinedMotion {
    static let pressScale: CGFloat = 0.965
    static let pressDuration: TimeInterval = 0.32
    static let pressDamping: CGFloat = 0.62
    static let layoutDuration: TimeInterval = 0.45
    static let tabDuration: TimeInterval = 0.26
    static let respondDuration: TimeInterval = 0.20
    static let exitDuration: TimeInterval = 0.15
    static let digitDuration: TimeInterval = 0.26
    static let coverCrossfade: TimeInterval = 0.35
    static let liveCoverPeriod: TimeInterval = 3.4
    static let liveCoverSweep: TimeInterval = 3.8
}
