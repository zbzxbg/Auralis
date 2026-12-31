import AudioToolbox
import CoreAudio
import Foundation
import os

/// 音频效果（十段图形 EQ + 低/高架 + 压缩器 + 耳机交叉馈送 + 前置增益）的 DSP 层。
///
/// 插入点：**包住源单元的 render callback**。这台机器上的音频图是「Spotify 自己的源单元
/// （回调供数据）→ 连接 → RemoteIO」：原回调把 PCM 填进 `ioData`，紧接着那个单元把数据
/// 交给 RemoteIO。所以"原回调返回之后、数据离开单元之前"是我们唯一能做到**零额外缓冲、
/// 零额外延迟**地改样本的位置。
///
/// 一条链的顺序：前置 → 低频架 → 高频架 → 十段 peaking → 压缩器 → 交叉馈送 → 峰值限幅。
/// 架式在 ten-band 之前、压缩器在后：先定音色再压动态，压缩器看到的是用户最终想要的
/// 频谱；交叉馈送必须拿到**左右两个声道**，所以它放在逐帧层（见 `renderFrame`）；
/// 限幅在最后一道，峰值目标 −0.5 dBFS，末尾的硬钳位只是安全网。
///
/// 三条纪律：
/// · 回调包装在 tap 装好之后**总是装上**：关掉 DSP 时只是"原回调 + 一次立刻返回的空调用"，
///   这样开关可以立即生效，不必为了装/卸包装重启；
/// · render 线程上不分配、不等锁：参数用 `trylock` 拷一份到 render 本地的缓冲，拿不到锁就
///   用上一份；
/// · 系数（EQ / 架式 / 前置 / 采样率）在主线程或音频控制线程算好，render 线程只做乘加。
///
/// 块内布局由 buffer list 自己决定（一个 buffer 多声道 = 交错；多个 buffer = 非交错），
/// 不依赖格式标志：标志来自 control 线程，块却是实时线程拿到的，两者不一致时按实际布局走
/// 才不会把声道拆错。
enum AudioDSP {

    static let logTag = "AudioDSP"
    static let bandCount = AudioDSPBands.count
    /// 滤波链容量：默认用满 12 段（两个架式 + 十段），AutoEq 的参数均衡一般 10 段。
    private static let chainCapacity = AudioDSPFilterChain.maxFilters
    /// 每组系数 5 个 double：b0, b1, b2, a1, a2。
    private static let coefficientStride = 5
    /// 只处理前两个声道：这套链路是给立体声播放用的，多声道布局其余声道原样放行。
    private static let maxChannels = 2
    /// 交叉馈送延迟线：最大延迟 + 1，读写下标错开一格不会撞上自己。

    private static let lock: UnsafeMutablePointer<os_unfair_lock> = {
        let pointer = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        pointer.initialize(to: os_unfair_lock())
        return pointer
    }()

    // MARK: - 参数（主线程 / 音频控制线程写，render 线程 trylock 拷贝）

    private static var enabled = false
    private static var preampLinear = 1.0
    private static var sampleRate = 0.0
    /// 开关和交叉馈送拓扑变化时递增；render 发现它变了就清滤波状态。
    /// EQ/架式/预设参数只更新目标系数，由 render 线程平滑过渡。
    private static var resetCounter: UInt32 = 0
    private static var sourceFormat: AudioStreamBasicDescription?

    /// 链上要设计的滤波器。默认是两个架式 + 十段；接了 AutoEq 就是文件里的那几条。
    private static var chainSpecs: [AudioDSPFilterSpec] = []
    /// 自定义链（AutoEq 的参数均衡）；`nil` = 回到"两个架式 + 十段"。
    private static var customChain: AudioDSPFilterChain?
    private static var chainCount = 0
    private static var companderAmount = 0.0
    /// 压缩器的速度（0…1，0.5 = 原来的 3 ms / 120 ms）。
    private static var companderSpeed = 0.5
    private static var crossfeedLevel = 0
    /// 左右平衡（−1…1，0 居中），只在 render 侧换成两路增益。
    private static var balance = 0.0

    private static var companderParameters = AudioDSPCompander.Parameters.bypass
    private static var crossfeedSettings = AudioDSPCrossfeed.bypass
    /// 新增效果链的开关与参数（主线程写，render 线程 trylock 拷贝）。
    private static var companderEnabled = true
    private static var multibandEnabled = false
    private static var multibandGains = AudioDSPMultiband.defaultGains
    private static var multibandTime = AudioDSPMultiband.defaultTime
    private static var wideningEnabled = false
    private static var wideningLevel = AudioDSPWidening.defaultLevel
    private static var bassBoostEnabled = false
    private static var bassBoostGainDb = AudioDSPBassLift.defaultGainDb
    private static var reverbEnabled = false
    private static var reverbPreset = AudioDSPReverb.defaultPreset
    private static var reverbAmount = AudioDSPReverb.defaultAmount
    private static var tubeEnabled = false
    private static var tubeDriveDb = AudioDSPTube.defaultDriveDb
    private static var postGainDb = 0.0
    private static var limiterEnabled = true
    private static var limiterThresholdDb = AudioDSPLimiter.defaultThresholdDb
    private static var limiterReleaseMs = AudioDSPLimiter.defaultReleaseMs

    // MARK: - 脉冲响应（卷积）

    /// 卷积写在逐样本链里（`convolve`），不在块上：链上其余每一段都是逐样本的，
    /// 插在块上就得为它单独维护一套块边界与状态，而收益只有一次循环的外提。
    /// Direct-form impulse capacity: 4096 taps (about 85 ms at 48 kHz), up from the original
    /// 1024-tap limit. Longer room responses still wait for the partitioned FFT path.
    private static let impulseCapacity = 4096
    /// 主线程按"这份 IR + 这个采样率"算好的抽头，等 render 在块首取走。
    private static var pendingImpulseTaps: UnsafeMutablePointer<Double> =
        makeZeros(impulseCapacity * maxChannels)
    private static var pendingImpulseTapCount = 0
    private static var pendingImpulseStereo = false
    /// `pendingImpulseTaps` 换过几次；render 发现它变了才做那一次拷贝。
    private static var impulseGeneration: UInt32 = 0
    private static var pendingLongConvolver: AudioDSPLongFIR?
    private static var longConvolverGeneration: UInt32 = 0
    private static var retiredLongConvolvers: [AudioDSPLongFIR] = []
    /// 已经发布出去的抽头来自哪一份 IR（`AudioDSPImpulseLibrary.token`）与哪个采样率。
    private static var publishedImpulseToken = -1
    private static var publishedImpulseRate = 0.0
    /// 湿/干比（0 = 直通，1 = 全湿）。开关只看 `AudioDSP.enabled`，这里只留比例。
    private static var impulseMix = 0.0

    // MARK: - 图形均衡 / AutoEq 的最小相位 FIR

    /// 图形均衡/AutoEq 的任意频点曲线走真正的 min-phase FIR（48 kHz 下 4096 抽头，约 85 ms），
    /// 不再把曲线采样到 15 个固定频点。渲染侧逐样本卷积；曲线激活时主 biquad 链让位。
    private static let curveCapacity = 4096
    private static var curveSpec: AudioDSPGraphicEQCurve?
    private static var pendingCurveTaps = makeZeros(curveCapacity)
    private static var pendingCurveTapCount = 0
    private static var curveGeneration: UInt32 = 0
    private static var curvePublishedRate = 0.0

    /// 被包装过回调的源单元（只为状态提示与日志：`nil` 说明这次启动还没接管）。
    private(set) static var wrappedUnit: AudioUnit?

    private static var coefficients: UnsafeMutablePointer<Double> = makeIdentity(chainCapacity)

    // MARK: - render 线程本地副本

    private static var renderCoefficients: UnsafeMutablePointer<Double> = makeIdentity(chainCapacity)
    private static var renderTargetCoefficients: UnsafeMutablePointer<Double> = makeIdentity(chainCapacity)
    /// 这一块真正要跑几段；空出来的槽位恒等，跑不跑都一样。
    private static var renderChainCount = 0
    private static let renderFilterIndices: UnsafeMutablePointer<Int> = {
        let pointer = UnsafeMutablePointer<Int>.allocate(capacity: chainCapacity)
        pointer.initialize(repeating: 0, count: chainCapacity)
        return pointer
    }()
    private static var renderFilterCount = 0

    /// 每段 × 每声道 × 两个状态量。
    private static var renderStates: UnsafeMutablePointer<Double> = makeZeros(chainCapacity * maxChannels * 2)

    /// 每个声道一个压缩器包络。
    private static var renderCompanderEnvelopes: UnsafeMutablePointer<Double> = makeZeros(maxChannels)
    private static var renderCompanderParameters = AudioDSPCompander.Parameters.bypass
    private static var renderCompanderTargetParameters = AudioDSPCompander.Parameters.bypass
    private static var renderCompanderMix = 0.0
    private static var renderCompanderTargetMix = 0.0

    /// 交叉馈送：系数按采样率算好直接换；"湿声混入量"逐块平滑（开关时的淡入淡出靠它）。
    private static var renderCrossfeedSettings = AudioDSPCrossfeed.bypass
    private static var renderCrossfeedTargetSettings = AudioDSPCrossfeed.bypass
    private static var renderCrossfeedMix = 0.0
    private static var renderCrossfeedTargetMix = 0.0
    /// 每个声道各一份：低通输出、highboost 输出、上一拍输入。
    private static var renderCrossfeedLowState: UnsafeMutablePointer<Double> = makeZeros(maxChannels)
    private static var renderCrossfeedHighState: UnsafeMutablePointer<Double> = makeZeros(maxChannels)
    private static var renderCrossfeedPreviousInput: UnsafeMutablePointer<Double> = makeZeros(maxChannels)

    /// 限幅器：左右共用一份增益。释放系数由采样率算好（主线程），render 侧只做乘加。
    private static var limiterRelease = 0.99987
    private static var renderLimiterRelease = 0.99987
    private static var renderLimiterReleaseTarget = 0.99987
    private static var renderLimiterGain = 1.0
    /// 只有 DSP 打开时限幅才生效：关闭时的淡出必须真的逐位回到原声。
    private static var renderLimiterActive = false

    /// 卷积：抽头（每声道 `impulseCapacity` 个）与历史（每声道两倍长，见 `convolve`）。
    private static var renderImpulseTaps: UnsafeMutablePointer<Double> =
        makeZeros(impulseCapacity * maxChannels)
    private static var renderImpulseHistory: UnsafeMutablePointer<Double> =
        makeZeros(impulseCapacity * maxChannels * 2)
    private static let renderImpulseCursors: UnsafeMutablePointer<Int> = {
        let pointer = UnsafeMutablePointer<Int>.allocate(capacity: maxChannels)
        pointer.initialize(repeating: 0, count: maxChannels)
        return pointer
    }()
    private static var renderImpulseTapCount = 0
    private static var renderImpulseStereo = false
    private static var renderImpulseMix = 0.0
    private static var renderImpulseTargetMix = 0.0
    private static var renderImpulseSeen: UInt32 = 0
    private static var renderLongConvolver: AudioDSPLongFIR?
    private static var renderLongSeen: UInt32 = 0
    private static let longBlockSize = AudioDSPLongFIR.blockSize
    private static var longBlockLeft = makeFloatZeros(longBlockSize)
    private static var longBlockRight = makeFloatZeros(longBlockSize)
    private static var longInputLeft = makeFloatZeros(longBlockSize)
    private static var longInputRight = makeFloatZeros(longBlockSize)
    private static var longInputCount = 0
    private static let longQueueCapacity = 512
    private static var longQueueLeft = makeFloatZeros(512)
    private static var longQueueRight = makeFloatZeros(512)
    private static var longQueueHead = 0
    private static var longQueueCount = 0
    private static var renderLongStreamRunning = false
    private static var renderCurveTaps = makeZeros(curveCapacity)
    private static var renderCurveTapCount = 0
    private static var renderCurveSeen: UInt32 = 0
    private static var renderCurveActive = false
    private static var renderCurveHistory = makeZeros(curveCapacity * maxChannels * 2)
    private static let renderCurveCursors: UnsafeMutablePointer<Int> = {
        let pointer = UnsafeMutablePointer<Int>.allocate(capacity: maxChannels)
        pointer.initialize(repeating: 0, count: maxChannels)
        return pointer
    }()

    /// 每个块（≈23ms）把“当前系数”往“目标系数”拉近的比例。
    ///
    /// 0.08 ⇒ 大约 28 个块（≈640ms）走完九成。大幅 EQ 变化时也给滤波器留出更缓的过渡；
    /// 直接切系数会让滤波器状态与冲激响应同时突变，听起来就是咔哒或爆音。
    private static let coefficientSmoothing = 0.08

    private static var renderEnabled = false
    private static var renderExtras: AudioDSPExtrasStages?
    private static var renderExtrasRate = 0.0

    // Newer stages (tube, multiband, bass, widener, reverb, limiter). Every audible transition goes
    // through a smoothed value: a per-sample one-pole for wet mixes and gains, a per-block one for
    // filters that are only re-designed at block boundaries. Toggling or dragging never steps the
    // signal and the stage keeps running while its wet mix fades out, so tails are not cut.
    private static var renderFrameSmoothing = 0.001
    private static var renderMultibandTargetMix = 0.0
    private static var renderMultibandMix = 0.0
    private static var renderMultibandGains = AudioDSPMultiband.defaultGains
    private static var renderMultibandTimeTarget = AudioDSPMultiband.defaultTime
    private static var renderMultibandTime = AudioDSPMultiband.defaultTime
    private static var renderWideningTargetMix = 0.0
    private static var renderWideningMix = 0.0
    private static var renderWideningLevelTarget = AudioDSPWidening.defaultLevel
    private static var renderWideningLevel = AudioDSPWidening.defaultLevel
    private static var renderBassTargetMix = 0.0
    private static var renderBassMix = 0.0
    private static var renderBassGainTargetDb = AudioDSPBassLift.defaultGainDb
    private static var renderBassBoostGainDb = AudioDSPBassLift.defaultGainDb
    private static var renderReverbRoomTarget = AudioDSPReverb.presets[AudioDSPReverb.defaultPreset].roomSize
    private static var renderReverbDampingTarget = AudioDSPReverb.presets[AudioDSPReverb.defaultPreset].damping
    private static var renderReverbWetTarget = 0.0
    private static var renderTubeTargetMix = 0.0
    private static var renderTubeMix = 0.0
    private static var renderTubeDriveTarget = AudioDSPTube.defaultDriveDb
    private static var renderTubeDriveDb = AudioDSPTube.defaultDriveDb
    private static var renderPostGain = 1.0
    private static var renderTargetPostGain = 1.0
    private static var renderLimiterTargetMix = 0.0
    private static var renderLimiterMix = 0.0
    private static var renderLimiterCeiling = AudioDSPLimiter.ceilingLinear
    private static var renderLimiterCeilingTarget = AudioDSPLimiter.ceilingLinear
    private static let renderMultibandAmounts: UnsafeMutablePointer<Double> = makeZeros(AudioDSPMultiband.bandCount)
    private static var renderMultibandAttack = 0.0
    private static var renderMultibandRelease = 0.0
    private static var renderMultibandSettle = 0.0
    private static var renderReverbRoom = 0.0
    private static var renderReverbDamping = 0.0
    private static var renderReverbWet = 0.0
    /// 这一块要不要真的处理。与 `renderEnabled` 分开：关开关时先淡出到恒等，再退出处理。
    private static var renderActive = false
    private static var renderPreamp = 1.0
    private static var renderTargetPreamp = 1.0
    /// 左右平衡的两路增益（render 侧逐块平滑过来）。1/1 就等于居中。
    private static var renderBalanceLeft = 1.0
    private static var renderBalanceRight = 1.0
    private static var renderTargetBalanceLeft = 1.0
    private static var renderTargetBalanceRight = 1.0
    private static var renderResetSeen: UInt32 = 0
    private static var statesResetRequested = false
    private static var renderBroken = false
    /// render 线程置位、主线程读：出过一次非有限样本就让刻度旁路，并只报一行。
    fileprivate static var brokenFlag = false

    private static var didReportBroken = false
    private static var didLogWrapped = false
    private static var didLogFormat = false
    private static var didLogActive = false
    private static var ticker: DispatchSourceTimer?

    // MARK: - 内存

    /// 一组恒等系数（每项 b0 = 1，其余 0）。全 0 会让输出恒为 0。
    private static func makeIdentity(_ count: Int) -> UnsafeMutablePointer<Double> {
        let pointer = UnsafeMutablePointer<Double>.allocate(capacity: max(count, 1) * coefficientStride)
        pointer.initialize(repeating: 0, count: max(count, 1) * coefficientStride)
        for index in 0..<count {
            pointer[index * coefficientStride] = 1
        }
        return pointer
    }

    private static func makeZeros(_ count: Int) -> UnsafeMutablePointer<Double> {
        let capacity = max(count, 1)
        let pointer = UnsafeMutablePointer<Double>.allocate(capacity: capacity)
        pointer.initialize(repeating: 0, count: capacity)
        return pointer
    }

    private static func makeFloatZeros(_ count: Int) -> UnsafeMutablePointer<Float> {
        let capacity = max(count, 1)
        let pointer = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        pointer.initialize(repeating: 0, count: capacity)
        return pointer
    }

    // MARK: - 状态

    /// 开关（UserDefaults 的那一颗）。
    static var isEnabled: Bool { UserDefaults.dspEnabled }

    /// 这次启动有没有真的接管音频输出。开关开着但这里是 false ⇒ 音频图是在开关生效之前
    /// 建好的，要重启 Spotify 才会走到我们的包装。
    static var isInsertActive: Bool { wrappedUnit != nil }

    // MARK: - 生命周期

    /// 启动 / 开关 / 设置页改动后调一次；幂等。
    static func syncWithSettings() {
        if isEnabled {
            // 钩子只在有消费者时才装；DSP 打开时也要算一个消费者。
            AudioTapService.ensureInstalled()
        }
        AudioDSPAutoEq.applyStoredChain()
        AudioDSPImpulseLibrary.loadStored()
        AudioDSPDeviceProfiles.start()
        reloadParameters()
        startTickerIfNeeded()
    }

    /// 把 UserDefaults 里的参数读进来重算系数（主线程）。滑杆每动一下就调。
    ///
    /// 这里**不清滤波状态**（除非开关状态或交叉馈送档位变了）：状态清零会砍掉正在衰减的
    /// 尾巴，拖动滑杆时每个事件一次、听起来就是连续的咔哒。系数本身由 render 侧逐块
    /// 平滑过去（见 `process`）。
    static func reloadParameters() {
        let bands = UserDefaults.dspBandGainsDb
        let preampDb = UserDefaults.dspPreampDb
        let lowShelf = UserDefaults.dspLowShelfDb
        let highShelf = UserDefaults.dspHighShelfDb
        let compander = UserDefaults.dspCompanderAmount
        let newCompanderSpeed = UserDefaults.dspCompanderSpeed
        let crossfeed = UserDefaults.dspCrossfeedLevel
        let newBalance = UserDefaults.dspBalance
        let newEnabled = UserDefaults.dspEnabled
        let newCompanderEnabled = UserDefaults.dspCompanderEnabled
        let newMultibandEnabled = UserDefaults.dspMultibandEnabled
        let newMultibandGains = UserDefaults.dspMultibandGains
        let newMultibandTime = UserDefaults.dspMultibandTime
        let newWideningEnabled = UserDefaults.dspWideningEnabled
        let newWideningLevel = UserDefaults.dspWideningLevel
        let newBassBoostEnabled = UserDefaults.dspBassBoostEnabled
        let newBassBoostGain = UserDefaults.dspBassBoostGainDb
        let newReverbEnabled = UserDefaults.dspReverbEnabled
        let newReverbPreset = UserDefaults.dspReverbPreset
        let newReverbAmount = UserDefaults.dspReverbAmount
        let newTubeEnabled = UserDefaults.dspTubeEnabled
        let newTubeDrive = UserDefaults.dspTubeDriveDb
        let newPostGainDb = UserDefaults.dspPostGainDb
        let newLimiterEnabled = UserDefaults.dspLimiterEnabled
        let newLimiterThreshold = UserDefaults.dspLimiterThresholdDb
        let newLimiterReleaseMs = UserDefaults.dspLimiterReleaseMs

        os_unfair_lock_lock(lock)
        // Do not increment resetCounter here. Clearing the render state on every settings change
        // cuts reverb tails, filter histories and envelopes mid-stream, which is heard as a pop.
        // Enabling fades in from clean state through renderActive; disabling fades out to exact
        // identity and resets only once it gets there. Crossfeed levels crossfade in the render side.
        enabled = newEnabled
        crossfeedLevel = crossfeed
        let specs = curveSpec != nil
            ? []
            : (customChain?.filters ?? defaultChainSpecs(bands: bands, lowShelf: lowShelf, highShelf: highShelf))
        if specs != chainSpecs {
            chainSpecs = specs
            // 系数会在 render 线程逐块平滑到新目标；保留 biquad 历史状态，
            // 避免切换预设时把连续信号突然截断成一次瞬态。
        }
        chainCount = min(specs.count, chainCapacity)
        let chainPreamp = customChain?.preampLinear ?? 1
        preampLinear = pow(10, preampDb / 20) * chainPreamp
        companderAmount = compander
        companderSpeed = min(max(newCompanderSpeed, 0), 1)
        companderEnabled = newCompanderEnabled
        multibandEnabled = newMultibandEnabled
        multibandGains = newMultibandGains
        multibandTime = newMultibandTime
        wideningEnabled = newWideningEnabled
        wideningLevel = newWideningLevel
        bassBoostEnabled = newBassBoostEnabled
        bassBoostGainDb = newBassBoostGain
        reverbEnabled = newReverbEnabled
        reverbPreset = newReverbPreset
        reverbAmount = newReverbAmount
        tubeEnabled = newTubeEnabled
        tubeDriveDb = newTubeDrive
        postGainDb = newPostGainDb
        limiterEnabled = newLimiterEnabled
        limiterThresholdDb = newLimiterThreshold
        limiterReleaseMs = newLimiterReleaseMs
        balance = min(max(newBalance, -1), 1)
        if sampleRate > 0 {
            recomputeCoefficientsLocked()
            recomputeImpulseLocked()
            recomputeCurveLocked()
        }
        os_unfair_lock_unlock(lock)
    }

    /// "两个架式 + 十段"这条默认链。
    ///
    /// 架式在设置页里是用斜率描述的，而链上的 `AudioDSPFilterSpec` 存 Q；两者按
    /// `shelfSlope` 的定义互为逆运算，换过去再换回来不改变听感。
    private static func defaultChainSpecs(bands: [Double],
                                          lowShelf: Double,
                                          highShelf: Double) -> [AudioDSPFilterSpec] {
        var specs: [AudioDSPFilterSpec] = []
        specs.append(.shelf(
            kind: .lowShelf,
            frequency: AudioDSPShelves.lowFrequency,
            gainDb: min(max(lowShelf, AudioDSPShelves.minGainDb), AudioDSPShelves.maxGainDb),
            slope: AudioDSPShelves.slope
        ))
        specs.append(.shelf(
            kind: .highShelf,
            frequency: AudioDSPShelves.highFrequency,
            gainDb: min(max(highShelf, AudioDSPShelves.minGainDb), AudioDSPShelves.maxGainDb),
            slope: AudioDSPShelves.slope
        ))
        for (index, frequency) in AudioDSPBands.frequencies.enumerated() {
            let raw = index < bands.count ? bands[index] : 0
            specs.append(AudioDSPFilterSpec(
                kind: .peaking,
                frequency: frequency,
                gainDb: min(max(raw, AudioDSPBands.minGainDb), AudioDSPBands.maxGainDb),
                q: AudioDSPBands.q
            ))
        }
        return Array(specs.prefix(chainCapacity))
    }

    /// 接一条自定义链（AutoEq 的参数均衡）；传 `nil` 回到"两个架式 + 十段"。
    ///
    /// 只换链，不动开关与压缩器/交叉馈送；系数照旧由 render 侧逐块平滑过去。
    static func applyChain(_ chain: AudioDSPFilterChain?) {
        os_unfair_lock_lock(lock)
        customChain = chain
        os_unfair_lock_unlock(lock)
        reloadParameters()
    }

    /// Install (or clear) a min-phase FIR curve for the GraphicEQ/AutoEq path.
    static func applyGraphicEQCurve(_ curve: AudioDSPGraphicEQCurve?) {
        os_unfair_lock_lock(lock)
        curveSpec = curve
        if let curve {
            if sampleRate > 0 {
                recomputeCurveTapsLocked(curve)
            }
        } else {
            pendingCurveTapCount = 0
            curveGeneration &+= 1
        }
        os_unfair_lock_unlock(lock)
        reloadParameters()
    }

    /// StreamFormat 那一拍（音频控制线程）。
    ///
    /// 只认"源单元"那一路：包装回调之前先记下最近一个**非输出单元**的格式；包装之后再
    /// 只接受同一个 unit 的格式更新。RemoteIO 的格式是硬件格式，拿来解释源单元的块没有意义。
    static func noteFormat(unit: AudioUnit, format: AudioStreamBasicDescription, isOutputUnit: Bool) {
        guard format.mSampleRate > 0 else { return }
        guard format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBitsPerChannel == 32 else { return }

        var line: String?
        os_unfair_lock_lock(lock)
        let matchesWrapped = wrappedUnit == nil ? !isOutputUnit : wrappedUnit == unit
        if matchesWrapped {
            sourceFormat = format
            sampleRate = format.mSampleRate
            recomputeCoefficientsLocked()
            recomputeImpulseLocked()
            resetCounter &+= 1
            if !didLogFormat {
                didLogFormat = true
                let interleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
                line = "[\(logTag)] source format \(Int(format.mSampleRate))Hz"
                    + " \(format.mChannelsPerFrame)ch interleaved=\(interleaved)"
            }
        }
        os_unfair_lock_unlock(lock)

        if let line { writeDebugLog(line) }
    }

    /// 包装回调时由 C 侧转进来记一下 unit，并按已记下的格式激活参数。
    fileprivate static func noteWrappedUnit(_ unit: AudioUnit) {
        var line: String?
        os_unfair_lock_lock(lock)
        wrappedUnit = unit
        if let format = sourceFormat, format.mSampleRate > 0 {
            sampleRate = format.mSampleRate
            recomputeCoefficientsLocked()
            recomputeImpulseLocked()
            resetCounter &+= 1
        }
        if !didLogWrapped {
            didLogWrapped = true
            line = "[\(logTag)] wrapped the source render callback (unit=\(unit)) — pass-through until enabled"
        }
        os_unfair_lock_unlock(lock)

        if let line { writeDebugLog(line) }
    }

    /// 重算滤波链、压缩器参数与交叉馈送设置（持锁调用）。
    ///
    /// 链上每一段按自己的种类（peaking / 低架 / 高架）、频率与 Q 设计；空槽位写恒等，
    /// 这样切换链长时不需要改数组尺寸，也不会把旧链的尾巴留在后面。
    private static func recomputeCoefficientsLocked() {
        guard sampleRate > 0 else { return }

        let count = min(chainCount, chainCapacity)
        for index in 0..<chainCapacity {
            let base = index * coefficientStride
            guard index < count else {
                setIdentity(coefficients, index: index)
                continue
            }
            let c = chainSpecs[index].coefficients(sampleRate: sampleRate)
            coefficients[base] = c.b0
            coefficients[base + 1] = c.b1
            coefficients[base + 2] = c.b2
            coefficients[base + 3] = c.a1
            coefficients[base + 4] = c.a2
        }

        companderParameters = AudioDSPCompander.parameters(amount: companderAmount, speed: companderSpeed, sampleRate: sampleRate)
        crossfeedSettings = AudioDSPCrossfeed.settings(level: crossfeedLevel, sampleRate: sampleRate)
        limiterRelease = AudioDSPLimiter.releaseCoefficient(
            sampleRate: sampleRate,
            releaseMs: AudioDSPLimiter.clampedReleaseMs(limiterReleaseMs)
        )
        // Building the newer stages allocates their delay lines. Do it here on the control thread
        // (the lock is held and the render side has not picked the new parameters yet) instead of
        // on the first render block that needs them.
        if renderExtras == nil || abs(renderExtrasRate - sampleRate) > 0.5 {
            renderExtras = AudioDSPExtrasStages(sampleRate: sampleRate)
            renderExtrasRate = sampleRate
        }
    }

    /// 把当前这一份 IR 按现在的采样率算成抽头，交给 render 侧取用（持锁调用）。
    ///
    /// 只在"换了一份 IR"「采样率变了」时重算并发布：滑杆每动一下都会走到这里，而重采样
    /// 1024 个抽头虽然不贵，也没有理由每次重做。
    private static func recomputeImpulseLocked() {
        guard let impulse = AudioDSPImpulseLibrary.current, sampleRate > 0 else {
            // No IR installed: fade the wet path out. The published taps are kept for the fade and
            // the generation is left alone; bumping it here would clear the render state on every
            // slider tick while no IR is installed, which is heard as popping.
            impulseMix = 0
            publishedImpulseToken = -1
            publishedImpulseRate = 0
            return
        }
        // The "Use the impulse response" switch gates the wet mix; without this the convolution was
        // audible whenever a file was stored, even with the switch off.
        impulseMix = UserDefaults.dspImpulseEnabled
            ? min(max(UserDefaults.dspImpulseMix, 0), 1)
            : 0

        let alreadyPublished = publishedImpulseToken == AudioDSPImpulseLibrary.token
            && abs(publishedImpulseRate - sampleRate) <= 0.5
            && (pendingImpulseTapCount > 0 || pendingLongConvolver != nil)
        guard !alreadyPublished else { return }

        // 导入的 IR 先按所选模式处理（原始 / 裁剪 −80 dB 尾部 / 最小相位），再做带限重采样；
        // 逐样本直接卷积仍受 `impulseCapacity`（4096 抽头，48 kHz 下约 85 ms）限制；
        // 更长的房间冲激响应仍要走尚未接入的分块 FFT 路径。
        let mode = AudioDSPImpulseMode(rawValue: UserDefaults.dspImpulseMode) ?? .original
        let full = impulse.processed(mode: mode).highQualityTaps(
            sampleRate: sampleRate,
            limit: AudioDSPImpulseTaps.longMaximum
        )
        guard let first = full.first else {
            impulseMix = 0
            return
        }
        let longest = full.map(\.count).max() ?? 0
        if longest > impulseCapacity {
            let convolver = AudioDSPLongFIR(responses: full, maxFrames: AudioDSPImpulseTaps.longMaximum)
            if let old = pendingLongConvolver { retiredLongConvolvers.append(old) }
            pendingLongConvolver = convolver
            longConvolverGeneration &+= 1
            pendingImpulseTapCount = 0
            publishedImpulseToken = AudioDSPImpulseLibrary.token
            publishedImpulseRate = sampleRate
            impulseGeneration &+= 1
            return
        }
        if let old = pendingLongConvolver {
            retiredLongConvolvers.append(old)
            pendingLongConvolver = nil
            longConvolverGeneration &+= 1
        }
        let taps = full.map { Array($0.prefix(impulseCapacity)) }
        let stereo = taps.count > 1
        for channel in 0..<maxChannels {
            // 单声道 IR 两个声道共用同一条：两声道各用一半（右声道没有第二条）才是错的。
            let source = stereo ? taps[min(channel, taps.count - 1)] : first
            let base = channel * impulseCapacity
            for index in 0..<impulseCapacity {
                pendingImpulseTaps[base + index] = index < source.count ? source[index] : 0
            }
        }
        pendingImpulseTapCount = min(first.count, impulseCapacity)
        pendingImpulseStereo = stereo
        publishedImpulseToken = AudioDSPImpulseLibrary.token
        publishedImpulseRate = sampleRate
        impulseGeneration &+= 1
    }

    /// Called on every parameter reload: only re-design when the curve has no taps at this rate.
    private static func recomputeCurveLocked() {
        guard let curve = curveSpec, sampleRate > 0 else {
            if pendingCurveTapCount != 0 {
                pendingCurveTapCount = 0
                curveGeneration &+= 1
            }
            return
        }
        if abs(curvePublishedRate - sampleRate) < 0.5, pendingCurveTapCount > 0 { return }
        recomputeCurveTapsLocked(curve)
    }

    private static func recomputeCurveTapsLocked(_ curve: AudioDSPGraphicEQCurve) {
        let taps = curve.minimumPhaseTaps(sampleRate: sampleRate)
        let available = min(taps.count, curveCapacity)
        // Trim the silent tail (and keep a flat curve at a single unity tap) so simple curves do
        // not pay the full direct-form cost of a 4096-tap convolution on every sample.
        var count = available
        while count > 1, abs(taps[count - 1]) < 1e-7 { count -= 1 }
        for index in 0..<count {
            pendingCurveTaps[index] = taps[index]
        }
        pendingCurveTapCount = count
        curvePublishedRate = sampleRate
        curveGeneration &+= 1
    }

    private static func startTickerIfNeeded() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { startTickerIfNeeded() }
            return
        }
        guard isEnabled else {
            ticker?.cancel()
            ticker = nil
            return
        }
        guard ticker == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 5, repeating: 5, leeway: .milliseconds(500))
        timer.setEventHandler { tick() }
        timer.resume()
        ticker = timer
    }

    /// 主线程每 5 秒看两眼：效果链是不是真的在跑、有没有把自己旁路了。各只报一次。
    private static func tick() {
        if !didLogActive, isEnabled, isInsertActive {
            didLogActive = true
            writeDebugLog(
                "[\(logTag)] chain active — preamp, \(chainCount) filters,"
                    + " compander and crossfeed run on every block"
            )
        }
        guard brokenFlag, !didReportBroken else { return }
        didReportBroken = true
        writeDebugLog(
            "[\(logTag)] chain bypassed itself — a non-finite sample came out; output passes through"
        )
    }

    // MARK: - render 线程

    /// 原回调已经把 PCM 填进 `ioData` 了：在这里就地改样本。
    ///
    /// 开 / 关都不是"立刻切"：打开时从恒等系数淡入，关掉时先把系数拉回恒等再停处理。
    /// 否则"处理 ⇄ 不处理"的突变本身就是一声咔哒。
    fileprivate static func process(ioData: UnsafeMutableRawPointer?, numberFrames: UInt32) {
        guard let ioData, numberFrames > 0 else { return }

        // 卡拉OK这条链**必须在 DSP 的开关判断之前**跑：它有自己的开关，而且
        // 关掉 EQ 的用户照样要能用人声消除。它自己判开关、自己直接返回。
        KaraokeEngine.process(ioData: ioData, numberFrames: numberFrames)

        if os_unfair_lock_trylock(lock) {
            if enabled {
                copy(coefficients, to: renderTargetCoefficients, count: chainCapacity)
                renderChainCount = chainCount
                renderTargetPreamp = preampLinear
                let balanceGains = AudioDSPBalance.gains(balance: balance)
                renderTargetBalanceLeft = balanceGains.left
                renderTargetBalanceRight = balanceGains.right
                renderCompanderTargetParameters = companderParameters
                renderCompanderTargetMix = (companderEnabled && !companderParameters.isBypass) ? 1 : 0
                renderCrossfeedTargetSettings = crossfeedSettings
                renderCrossfeedTargetMix = crossfeedSettings.isBypass ? 0 : 1
                renderLimiterReleaseTarget = limiterRelease
                renderImpulseTargetMix = impulseMix

                renderTubeTargetMix = tubeEnabled ? 1 : 0
                renderTubeDriveTarget = AudioDSPTube.clamped(tubeDriveDb)

                var multibandActive = false
                for index in 0..<AudioDSPMultiband.bandCount where abs(multibandGains[index]) >= 0.0001 {
                    multibandActive = true
                    break
                }
                renderMultibandTargetMix = (multibandEnabled && multibandActive) ? 1 : 0
                renderMultibandGains = multibandGains
                renderMultibandTimeTarget = AudioDSPMultiband.clampedTime(multibandTime)

                renderWideningTargetMix = wideningEnabled ? 1 : 0
                renderWideningLevelTarget = AudioDSPWidening.clamped(wideningLevel)
                renderBassTargetMix = bassBoostEnabled ? 1 : 0
                renderBassGainTargetDb = AudioDSPBassLift.clamped(bassBoostGainDb)

                let reverbTarget = AudioDSPReverb.presets[AudioDSPReverb.clampedPreset(reverbPreset)]
                renderReverbRoomTarget = reverbTarget.roomSize
                renderReverbDampingTarget = reverbTarget.damping
                renderReverbWetTarget = reverbEnabled
                    ? reverbTarget.wet * AudioDSPReverb.clampedAmount(reverbAmount) / 100
                    : 0

                renderTargetPostGain = pow(10, postGainDb / 20)
                renderLimiterTargetMix = limiterEnabled ? 1 : 0
                renderLimiterCeilingTarget = AudioDSPLimiter.ceilingLinear(thresholdDb: limiterThresholdDb)
            } else {
                // 关闭时的目标 = 恒等：系数往恒等滑，信号就淡回原声。
                setTargetsIdentity()
            }
            renderEnabled = enabled
            if resetCounter != renderResetSeen {
                renderResetSeen = resetCounter
                statesResetRequested = true
            }
            if impulseGeneration != renderImpulseSeen {
                renderImpulseSeen = impulseGeneration
                renderImpulseTapCount = pendingImpulseTapCount
                renderImpulseStereo = pendingImpulseStereo
                for index in 0..<(impulseCapacity * maxChannels) {
                    renderImpulseTaps[index] = pendingImpulseTaps[index]
                }
                // Only the impulse history belongs to the impulse: clearing the whole chain here
                // wiped live EQ, tube and reverb state when a different IR was loaded.
                for index in 0..<(impulseCapacity * maxChannels * 2) {
                    renderImpulseHistory[index] = 0
                }
                for channel in 0..<maxChannels {
                    renderImpulseCursors[channel] = 0
                }
            }
            if curveGeneration != renderCurveSeen {
                renderCurveSeen = curveGeneration
                renderCurveTapCount = min(pendingCurveTapCount, curveCapacity)
                for index in 0..<renderCurveTapCount {
                    renderCurveTaps[index] = pendingCurveTaps[index]
                }
                for index in 0..<(curveCapacity * maxChannels * 2) {
                    renderCurveHistory[index] = 0
                }
                for channel in 0..<maxChannels {
                    renderCurveCursors[channel] = 0
                }
                renderCurveActive = renderCurveTapCount > 0
            }
            if longConvolverGeneration != renderLongSeen {
                renderLongSeen = longConvolverGeneration
                renderLongConvolver = pendingLongConvolver
                renderLongConvolver?.reset()
                longInputCount = 0
                longQueueHead = 0
                longQueueCount = 0
                renderLongStreamRunning = false
            }
            os_unfair_lock_unlock(lock)
        }

        if renderEnabled, !renderActive {
            // 刚打开：把"当前系数"放回恒等再往目标滑，效果是淡入而不是硬切。
            renderActive = true
            statesResetRequested = true
            setIdentityCoefficients()
        }

        if statesResetRequested {
            statesResetRequested = false
            renderBroken = false
            resetStates()
        }
        guard renderActive else { return }
        renderFrameSmoothing = sampleRate > 0 ? 1 - exp(-1 / (0.015 * sampleRate)) : 0.001

        smoothTowardsTarget()

        if renderBroken { return }
        if !renderEnabled, isCurrentIdentity() {
            // 淡出已经走完：之后每块只剩一次 trylock。
            renderActive = false
            resetStates()
            return
        }

        updateRenderFilterIndices()

        let buffers = UnsafeMutableAudioBufferListPointer(
            ioData.assumingMemoryBound(to: AudioBufferList.self)
        )
        let frames = Int(numberFrames)
        guard buffers.count >= 1 else { return }

        if buffers.count == 1 {
            // 交错（或多声道挤在一个 buffer 里）：L R L R …
            processInterleaved(buffer: buffers[0], frames: frames)
        } else {
            // 非交错：一个 buffer 一个声道。
            processPlanar(buffers: buffers, frames: frames)
        }
        if let convolver = renderLongConvolver, renderImpulseTapCount == 0,
           renderImpulseMix > 1e-5 || renderImpulseTargetMix > 1e-5 {
            if !renderLongStreamRunning {
                renderLongStreamRunning = true
                convolver.reset()
                longInputCount = 0
                longQueueHead = 0
                longQueueCount = 0
            }
            applyLongStream(convolver, buffers: buffers, frames: frames)
        } else {
            renderLongStreamRunning = false
        }
    }

    private static func copy(_ source: UnsafeMutablePointer<Double>,
                             to destination: UnsafeMutablePointer<Double>,
                             count: Int) {
        for index in 0..<(count * coefficientStride) {
            destination[index] = source[index]
        }
    }

    private static func resetStates() {
        for index in 0..<(chainCapacity * maxChannels * 2) {
            renderStates[index] = 0
        }
        for channel in 0..<maxChannels {
            renderCompanderEnvelopes[channel] = 0
            renderCrossfeedLowState[channel] = 0
            renderCrossfeedHighState[channel] = 0
            renderCrossfeedPreviousInput[channel] = 0
        }
        renderLimiterGain = 1
        for index in 0..<(impulseCapacity * maxChannels * 2) {
            renderImpulseHistory[index] = 0
        }
        for channel in 0..<maxChannels {
            renderImpulseCursors[channel] = 0
            renderCurveCursors[channel] = 0
        }
        for index in 0..<(curveCapacity * maxChannels * 2) {
            renderCurveHistory[index] = 0
        }
        renderExtras?.reset()
    }

    /// 把"当前"系数摆成恒等（b0 = 1，其余 0），前置 1.0、压缩器与交叉馈送退到 0 ——
    /// 逐位等于原声。
    private static func setIdentityCoefficients() {
        for index in 0..<chainCapacity {
            setIdentity(renderCoefficients, index: index)
        }
        renderPreamp = 1
        renderBalanceLeft = 1
        renderBalanceRight = 1
        renderCompanderMix = 0
        renderCrossfeedMix = 0
        renderImpulseMix = 0
        renderPostGain = 1
        renderLimiterGain = 1
        renderLimiterCeiling = AudioDSPLimiter.ceilingLinear

        // Start every newer stage from fully dry with its smoothed values already at the first
        // targets, so switching the chain on fades each stage in instead of stepping into it.
        renderTubeMix = 0
        renderTubeDriveDb = renderTubeDriveTarget
        renderMultibandMix = 0
        renderMultibandTime = renderMultibandTimeTarget
        for index in 0..<AudioDSPMultiband.bandCount {
            renderMultibandAmounts[index] = 0
        }
        renderWideningMix = 0
        renderWideningLevel = renderWideningLevelTarget
        renderBassMix = 0
        renderBassBoostGainDb = renderBassGainTargetDb
        renderReverbWet = 0
        renderReverbRoom = renderReverbRoomTarget
        renderReverbDamping = renderReverbDampingTarget
        renderLimiterMix = 0
        renderLimiterRelease = renderLimiterReleaseTarget
        renderCompanderParameters = renderCompanderTargetParameters.isBypass
            ? AudioDSPCompander.Parameters.bypass
            : renderCompanderTargetParameters
        renderCrossfeedSettings = renderCrossfeedTargetSettings.isBypass
            ? AudioDSPCrossfeed.bypass
            : renderCrossfeedTargetSettings
    }

    private static func setTargetsIdentity() {
        for index in 0..<chainCapacity {
            setIdentity(renderTargetCoefficients, index: index)
        }
        renderTargetPreamp = 1
        renderTargetBalanceLeft = 1
        renderTargetBalanceRight = 1
        renderCompanderTargetMix = 0
        renderCrossfeedTargetMix = 0
        renderImpulseTargetMix = 0
        renderTargetPostGain = 1
        renderTubeTargetMix = 0
        renderMultibandTargetMix = 0
        renderWideningTargetMix = 0
        renderBassTargetMix = 0
        renderReverbWetTarget = 0
        renderLimiterTargetMix = 0
    }

    private static func setIdentity(_ coefficients: UnsafeMutablePointer<Double>, index: Int) {
        let base = index * coefficientStride
        coefficients[base] = 1
        coefficients[base + 1] = 0
        coefficients[base + 2] = 0
        coefficients[base + 3] = 0
        coefficients[base + 4] = 0
    }

    private static func isIdentity(_ coefficients: UnsafeMutablePointer<Double>, index: Int) -> Bool {
        let base = index * coefficientStride
        if abs(coefficients[base] - 1) > 1e-6 { return false }
        for offset in 1..<coefficientStride where abs(coefficients[base + offset]) > 1e-6 {
            return false
        }
        return true
    }

    /// 淡出是否已经到位（系数全恒等、前置 1.0、压缩器与交叉馈送都到 0）。
    private static func isCurrentIdentity() -> Bool {
        for index in 0..<chainCapacity where !isIdentity(renderCoefficients, index: index) {
            return false
        }
        return abs(renderPreamp - 1) <= 1e-6
            && abs(renderBalanceLeft - 1) <= 1e-6
            && abs(renderBalanceRight - 1) <= 1e-6
            && abs(renderCompanderMix) <= 1e-6
            && abs(renderCrossfeedMix) <= 1e-6
            && abs(renderImpulseMix) <= 1e-6
            && abs(renderPostGain - 1) <= 1e-6
            && abs(renderTubeMix) <= 1e-6
            && abs(renderMultibandMix) <= 1e-6
            && abs(renderWideningMix) <= 1e-6
            && abs(renderBassMix) <= 1e-6
            && abs(renderReverbWet) <= 1e-6
            && abs(renderLimiterMix) <= 1e-6
    }

    /// 逐块把"当前系数 / 前置 / 两个混入量"往目标推一步。
    ///
    /// 这是"拖滑杆不咔哒"的关键：直接换系数等于让滤波器的冲激响应瞬间跳变，听感就是一格
    /// 一格的脆响。这里的步长很小（滑杆一档 0.5 dB），插值出来的中间系数仍在稳定范围内。
    private static func smoothTowardsTarget() {
        smooth(renderCoefficients, towards: renderTargetCoefficients, count: chainCapacity)

        let preampDifference = renderTargetPreamp - renderPreamp
        renderPreamp = abs(preampDifference) < 1e-6
            ? renderTargetPreamp
            : renderPreamp + preampDifference * coefficientSmoothing

        // 平衡一次拖过中点时两路都要跟着走；各自平滑，避免一边先到、声像横跳一下。
        let leftBalanceDifference = renderTargetBalanceLeft - renderBalanceLeft
        renderBalanceLeft = abs(leftBalanceDifference) < 1e-6
            ? renderTargetBalanceLeft
            : renderBalanceLeft + leftBalanceDifference * coefficientSmoothing

        let rightBalanceDifference = renderTargetBalanceRight - renderBalanceRight
        renderBalanceRight = abs(rightBalanceDifference) < 1e-6
            ? renderTargetBalanceRight
            : renderBalanceRight + rightBalanceDifference * coefficientSmoothing

        let mixDifference = renderCompanderTargetMix - renderCompanderMix
        renderCompanderMix = abs(mixDifference) < 1e-6
            ? renderCompanderTargetMix
            : renderCompanderMix + mixDifference * coefficientSmoothing

        let crossfeedMixDifference = renderCrossfeedTargetMix - renderCrossfeedMix
        renderCrossfeedMix = abs(crossfeedMixDifference) < 1e-6
            ? renderCrossfeedTargetMix
            : renderCrossfeedMix + crossfeedMixDifference * coefficientSmoothing

        let impulseMixDifference = renderImpulseTargetMix - renderImpulseMix
        renderImpulseMix = abs(impulseMixDifference) < 1e-6
            ? renderImpulseTargetMix
            : renderImpulseMix + impulseMixDifference * coefficientSmoothing

        let postGainDifference = renderTargetPostGain - renderPostGain
        renderPostGain = abs(postGainDifference) < 1e-6
            ? renderTargetPostGain
            : renderPostGain + postGainDifference * coefficientSmoothing

        let ceilingDifference = renderLimiterCeilingTarget - renderLimiterCeiling
        renderLimiterCeiling = abs(ceilingDifference) < 1e-7
            ? renderLimiterCeilingTarget
            : renderLimiterCeiling + ceilingDifference * coefficientSmoothing

        // Compander parameters are smoothed per block and the stage is faded by its wet mix, so
        // dragging amount or speed no longer steps the gain. While the target is bypass the current
        // parameters are kept and only the mix leaves, which avoids releasing compression abruptly.
        let companderTarget = renderCompanderTargetParameters
        if !companderTarget.isBypass {
            if renderCompanderParameters.isBypass {
                renderCompanderParameters = companderTarget
            } else {
                renderCompanderParameters.thresholdDb = smoothValue(renderCompanderParameters.thresholdDb, towards: companderTarget.thresholdDb)
                renderCompanderParameters.ratio = smoothValue(renderCompanderParameters.ratio, towards: companderTarget.ratio)
                renderCompanderParameters.makeupDb = smoothValue(renderCompanderParameters.makeupDb, towards: companderTarget.makeupDb)
                renderCompanderParameters.attackCoefficient = smoothValue(renderCompanderParameters.attackCoefficient, towards: companderTarget.attackCoefficient)
                renderCompanderParameters.releaseCoefficient = smoothValue(renderCompanderParameters.releaseCoefficient, towards: companderTarget.releaseCoefficient)
            }
        }

        // Crossfeed levels blend into each other; the previous level stays in place while the mix fades out.
        let crossfeedTarget = renderCrossfeedTargetSettings
        if !crossfeedTarget.isBypass {
            if renderCrossfeedSettings.isBypass {
                renderCrossfeedSettings = crossfeedTarget
            } else {
                renderCrossfeedSettings.lowFilterGain = smoothValue(renderCrossfeedSettings.lowFilterGain, towards: crossfeedTarget.lowFilterGain)
                renderCrossfeedSettings.lowFilterPole = smoothValue(renderCrossfeedSettings.lowFilterPole, towards: crossfeedTarget.lowFilterPole)
                renderCrossfeedSettings.highFilterGain = smoothValue(renderCrossfeedSettings.highFilterGain, towards: crossfeedTarget.highFilterGain)
                renderCrossfeedSettings.highFilterFeedForward = smoothValue(renderCrossfeedSettings.highFilterFeedForward, towards: crossfeedTarget.highFilterFeedForward)
                renderCrossfeedSettings.highFilterPole = smoothValue(renderCrossfeedSettings.highFilterPole, towards: crossfeedTarget.highFilterPole)
                renderCrossfeedSettings.makeup = smoothValue(renderCrossfeedSettings.makeup, towards: crossfeedTarget.makeup)
            }
        }

        renderMultibandTime = smoothValue(renderMultibandTime, towards: renderMultibandTimeTarget)
        let multiband = AudioDSPMultiband.coefficients(timeConstant: renderMultibandTime, sampleRate: sampleRate)
        renderMultibandAttack = multiband.attack
        renderMultibandRelease = multiband.release
        renderMultibandSettle = multiband.settle
    }

    private static func smoothValue(_ current: Double, towards target: Double) -> Double {
        let difference = target - current
        if abs(difference) < 1e-7 { return target }
        return current + difference * coefficientSmoothing
    }

    private static func smooth(_ current: UnsafeMutablePointer<Double>,
                               towards target: UnsafeMutablePointer<Double>,
                               count: Int) {
        let total = count * coefficientStride
        for index in 0..<total {
            let difference = target[index] - current[index]
            current[index] = abs(difference) < 1e-7
                ? target[index]
                : current[index] + difference * coefficientSmoothing
        }
    }

    /// Select once per block, not once per sample. Keep original slots and order so smoothing
    /// and delay states remain valid when a band fades in or returns to exact identity.
    private static func updateRenderFilterIndices() {
        renderFilterCount = 0
        for index in 0..<renderChainCount {
            let base = index * coefficientStride
            let stateBase = index * maxChannels * 2
            let c = BiquadCoefficients(
                b0: renderCoefficients[base], b1: renderCoefficients[base + 1],
                b2: renderCoefficients[base + 2], a1: renderCoefficients[base + 3],
                a2: renderCoefficients[base + 4]
            )
            if c.canSkip(
                leftZ1: renderStates[stateBase], leftZ2: renderStates[stateBase + 1],
                rightZ1: renderStates[stateBase + 2], rightZ2: renderStates[stateBase + 3]
            ) { continue }
            renderFilterIndices[renderFilterCount] = index
            renderFilterCount += 1
        }
    }

    private static func processInterleaved(buffer: AudioBuffer, frames: Int) {
        guard let raw = buffer.mData else { return }
        let channelCount = Int(buffer.mNumberChannels)
        guard channelCount >= 1 else { return }
        let samples = raw.assumingMemoryBound(to: Float.self)
        let available = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
        let total = min(frames * channelCount, available)
        let stereo = channelCount >= 2

        var frame = 0
        while frame * channelCount < total {
            let base = frame * channelCount
            let leftInput = Double(samples[base])
            let rightInput = stereo ? Double(samples[base + 1]) : nil
            let (left, right) = renderFrame(left: leftInput, right: rightInput)
            samples[base] = left
            if stereo, let right { samples[base + 1] = right }
            frame += 1
        }
    }

    private static func processPlanar(buffers: UnsafeMutableAudioBufferListPointer, frames: Int) {
        let usable = min(buffers.count, maxChannels)
        guard usable >= 1, let leftRaw = buffers[0].mData else { return }

        let left = leftRaw.assumingMemoryBound(to: Float.self)
        let leftAvailable = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
        let rightRaw: UnsafeMutableRawPointer? = usable >= 2 ? buffers[1].mData : nil
        let right = rightRaw?.assumingMemoryBound(to: Float.self)
        let rightAvailable = right == nil
            ? frames
            : Int(buffers[1].mDataByteSize) / MemoryLayout<Float>.size
        let frameCount = min(frames, min(leftAvailable, rightAvailable))

        for index in 0..<frameCount {
            let rightInput = right.map { Double($0[index]) }
            let (leftValue, rightValue) = renderFrame(left: Double(left[index]), right: rightInput)
            left[index] = leftValue
            if let right, let rightValue { right[index] = rightValue }
        }
    }

    /// Arbitrary-frame streaming adapter. Feeds processed dry samples into 256-frame FFT blocks
    /// and delays the emitted stream by one block (256 frames) so every callback, whatever its
    /// frame count, gets continuous wet/dry mixed output.
    private static func applyLongStream(
        _ convolver: AudioDSPLongFIR,
        buffers: UnsafeMutableAudioBufferListPointer,
        frames: Int
    ) {
        let mix = min(max(renderImpulseMix, 0), 1)
        if buffers.count >= 2, let leftRaw = buffers[0].mData, let rightRaw = buffers[1].mData {
            let left = leftRaw.assumingMemoryBound(to: Float.self)
            let right = rightRaw.assumingMemoryBound(to: Float.self)
            for index in 0..<frames {
                let (outL, outR) = longPush(convolver, dryL: left[index], dryR: right[index], mix: mix)
                left[index] = outL
                right[index] = outR
            }
            return
        }
        if buffers.count == 1, let raw = buffers[0].mData {
            let samples = raw.assumingMemoryBound(to: Float.self)
            let channelCount = max(1, Int(buffers[0].mNumberChannels))
            for index in 0..<frames {
                let base = index * channelCount
                let dryR: Float = channelCount >= 2 ? samples[base + 1] : 0
                let (outL, outR) = longPush(convolver, dryL: samples[base], dryR: dryR, mix: mix)
                samples[base] = outL
                if channelCount >= 2 { samples[base + 1] = outR }
            }
        }
    }

    @inline(__always)
    private static func longPush(
        _ convolver: AudioDSPLongFIR,
        dryL: Float,
        dryR: Float,
        mix: Double
    ) -> (Float, Float) {
        let block = longBlockSize
        longInputLeft[longInputCount] = dryL
        longInputRight[longInputCount] = dryR
        longInputCount += 1
        if longInputCount == block {
            for i in 0..<block {
                longBlockLeft[i] = longInputLeft[i]
                longBlockRight[i] = longInputRight[i]
            }
            convolver.process(left: longBlockLeft, right: longBlockRight, frames: block)
            for i in 0..<block {
                let tail = (longQueueHead + longQueueCount) % longQueueCapacity
                let wetL = Double(longBlockLeft[i])
                let wetR = Double(longBlockRight[i])
                longQueueLeft[tail] = Float(Double(longInputLeft[i]) + (wetL - Double(longInputLeft[i])) * mix)
                longQueueRight[tail] = Float(Double(longInputRight[i]) + (wetR - Double(longInputRight[i])) * mix)
                longQueueCount += 1
            }
            longInputCount = 0
        }
        guard longQueueCount > 0 else { return (0, 0) }
        let outL = longQueueLeft[longQueueHead]
        let outR = longQueueRight[longQueueHead]
        longQueueHead = (longQueueHead + 1) % longQueueCapacity
        longQueueCount -= 1
        return (outL, outR)
    }

    private static func applyLongConvolver(
        _ convolver: AudioDSPLongFIR,
        buffers: UnsafeMutableAudioBufferListPointer,
        frames: Int
    ) {
        let mix = min(max(renderImpulseMix, 0), 1)
        let block = longBlockSize
        if buffers.count >= 2, let leftRaw = buffers[0].mData, let rightRaw = buffers[1].mData {
            let left = leftRaw.assumingMemoryBound(to: Float.self)
            let right = rightRaw.assumingMemoryBound(to: Float.self)
            var offset = 0
            while offset + block <= frames {
                for i in 0..<block {
                    longBlockLeft[i] = left[offset + i]
                    longBlockRight[i] = right[offset + i]
                }
                convolver.process(left: longBlockLeft, right: longBlockRight, frames: block)
                for i in 0..<block {
                    let dryL = Double(left[offset + i])
                    let dryR = Double(right[offset + i])
                    let wetL = Double(longBlockLeft[i])
                    let wetR = Double(longBlockRight[i])
                    left[offset + i] = Float(dryL + (wetL - dryL) * mix)
                    right[offset + i] = Float(dryR + (wetR - dryR) * mix)
                }
                offset += block
            }
            return
        }
        if buffers.count == 1, let raw = buffers[0].mData {
            let samples = raw.assumingMemoryBound(to: Float.self)
            let channelCount = max(1, Int(buffers[0].mNumberChannels))
            guard channelCount >= 1 else { return }
            var offset = 0
            while offset + block <= frames {
                for i in 0..<block {
                    let base = (offset + i) * channelCount
                    longBlockLeft[i] = samples[base]
                    longBlockRight[i] = channelCount >= 2 ? samples[base + 1] : 0
                }
                convolver.process(left: longBlockLeft, right: longBlockRight, frames: block)
                for i in 0..<block {
                    let base = (offset + i) * channelCount
                    let dryL = Double(samples[base])
                    let wetL = Double(longBlockLeft[i])
                    samples[base] = Float(dryL + (wetL - dryL) * mix)
                    if channelCount >= 2 {
                        let dryR = Double(samples[base + 1])
                        let wetR = Double(longBlockRight[i])
                        samples[base + 1] = Float(dryR + (wetR - dryR) * mix)
                    }
                }
                offset += block
            }
        }
    }

    /// 一帧：两个声道各过一遍链，然后做一次交叉馈送，最后限幅。
    @inline(__always)
    private static func renderFrame(left: Double, right: Double?) -> (Float, Float?) {
        // Advanced every frame while the chain is active, not only while a stage is audible, so a
        // switch or slider move is always a ramp and never a step.
        let smoothing = renderFrameSmoothing
        renderTubeMix += (renderTubeTargetMix - renderTubeMix) * smoothing
        renderTubeDriveDb += (renderTubeDriveTarget - renderTubeDriveDb) * smoothing
        renderMultibandMix += (renderMultibandTargetMix - renderMultibandMix) * smoothing
        for index in 0..<AudioDSPMultiband.bandCount {
            renderMultibandAmounts[index] += (renderMultibandGains[index] - renderMultibandAmounts[index]) * smoothing
        }
        renderWideningMix += (renderWideningTargetMix - renderWideningMix) * smoothing
        renderWideningLevel += (renderWideningLevelTarget - renderWideningLevel) * smoothing
        renderBassMix += (renderBassTargetMix - renderBassMix) * smoothing
        renderBassBoostGainDb += (renderBassGainTargetDb - renderBassBoostGainDb) * smoothing
        renderReverbWet += (renderReverbWetTarget - renderReverbWet) * smoothing
        renderReverbRoom += (renderReverbRoomTarget - renderReverbRoom) * smoothing
        renderReverbDamping += (renderReverbDampingTarget - renderReverbDamping) * smoothing
        renderLimiterMix += (renderLimiterTargetMix - renderLimiterMix) * smoothing
        renderLimiterRelease += (renderLimiterReleaseTarget - renderLimiterRelease) * smoothing

        var leftValue = left * renderPreamp * renderBalanceLeft
        var rightValue = right.map { $0 * renderPreamp * renderBalanceRight }
        let stereo = rightValue != nil
        let extras = renderExtras

        // 电子管染色在前（非线性 + 2x 过采样），随后是七段压缩 / 扩展、动态低音、滤波链与静态压缩器。
        if let extras, stereo, renderTubeMix > 1e-6 || renderTubeTargetMix > 1e-6 {
            let dryLeft = leftValue
            let dryRight = rightValue ?? leftValue
            let (processedLeft, processedRight) = extras.tube.processFrame(
                left: dryLeft, right: dryRight, driveDb: renderTubeDriveDb
            )
            let mix = min(max(renderTubeMix, 0), 1)
            leftValue = dryLeft + (processedLeft - dryLeft) * mix
            rightValue = dryRight + (processedRight - dryRight) * mix
        }
        if let extras, stereo, renderMultibandMix > 1e-6 || renderMultibandTargetMix > 1e-6 {
            let dryLeft = leftValue
            let dryRight = rightValue ?? leftValue
            let (processedLeft, processedRight) = extras.multiband.processFrame(
                left: dryLeft, right: dryRight, amounts: renderMultibandAmounts,
                attack: renderMultibandAttack, release: renderMultibandRelease, settle: renderMultibandSettle)
            let mix = min(max(renderMultibandMix, 0), 1)
            leftValue = dryLeft + (processedLeft - dryLeft) * mix
            rightValue = dryRight + (processedRight - dryRight) * mix
        }
        if let extras, stereo, renderBassMix > 1e-6 || renderBassTargetMix > 1e-6 {
            let dryLeft = leftValue
            let dryRight = rightValue ?? leftValue
            let (processedLeft, processedRight) = extras.bass.processFrame(
                left: dryLeft, right: dryRight, maxGainDb: renderBassBoostGainDb
            )
            let mix = min(max(renderBassMix, 0), 1)
            leftValue = dryLeft + (processedLeft - dryLeft) * mix
            rightValue = dryRight + (processedRight - dryRight) * mix
        }

        leftValue = processChannel(leftValue, channel: 0)
        rightValue = rightValue.map { processChannel($0, channel: 1) }
        if renderCurveActive, renderCurveTapCount > 0 {
            leftValue = convolveCurve(channel: 0, input: leftValue)
            if let currentRight = rightValue {
                rightValue = convolveCurve(channel: 1, input: currentRight)
            }
        }

        if let currentRight = rightValue, renderCrossfeedMix > 1e-4 {
            let settings = renderCrossfeedSettings

            // 每个声道两条支路：低通（这一侧的"远处"版本）与 highboost（补回高频）。
            let lowLeft = settings.lowFilterGain * leftValue
                + settings.lowFilterPole * renderCrossfeedLowState[0]
            let lowRight = settings.lowFilterGain * currentRight
                + settings.lowFilterPole * renderCrossfeedLowState[1]
            let highLeft = settings.highFilterGain * leftValue
                + settings.highFilterFeedForward * renderCrossfeedPreviousInput[0]
                + settings.highFilterPole * renderCrossfeedHighState[0]
            let highRight = settings.highFilterGain * currentRight
                + settings.highFilterFeedForward * renderCrossfeedPreviousInput[1]
                + settings.highFilterPole * renderCrossfeedHighState[1]

            renderCrossfeedLowState[0] = lowLeft
            renderCrossfeedLowState[1] = lowRight
            renderCrossfeedHighState[0] = highLeft
            renderCrossfeedHighState[1] = highRight
            renderCrossfeedPreviousInput[0] = leftValue
            renderCrossfeedPreviousInput[1] = currentRight

            // 本侧的高频 + 对侧的低频，再乘上低频叠加的补偿增益。
            let wetLeft = (highLeft + lowRight) * settings.makeup
            let wetRight = (highRight + lowLeft) * settings.makeup

            let mix = renderCrossfeedMix
            leftValue += (wetLeft - leftValue) * mix
            rightValue = currentRight + (wetRight - currentRight) * mix
        }

        if let extras, stereo, renderWideningMix > 1e-6 || renderWideningTargetMix > 1e-6 {
            let dryLeft = leftValue
            let dryRight = rightValue ?? leftValue
            let (processedLeft, processedRight) = extras.widener.processFrame(
                left: dryLeft, right: dryRight, level: renderWideningLevel
            )
            let mix = min(max(renderWideningMix, 0), 1)
            leftValue = dryLeft + (processedLeft - dryLeft) * mix
            rightValue = dryRight + (processedRight - dryRight) * mix
        }

        if let extras, stereo, renderReverbWet > 1e-6 || renderReverbWetTarget > 1e-6 {
            let (l, r) = extras.reverb.processFrame(left: leftValue, right: rightValue ?? leftValue,
                                                    roomSize: renderReverbRoom, damping: renderReverbDamping, wet: renderReverbWet)
            leftValue += Double(l)
            rightValue = (rightValue ?? 0) + Double(r)
        }

        guard leftValue.isFinite, rightValue?.isFinite ?? true else {
            markBroken()
            return (0, rightValue == nil ? nil : 0)
        }

        // 后级增益在限幅之前：推高的峰值由限幅器接住。
        if abs(renderPostGain - 1) > 1e-6 {
            leftValue *= renderPostGain
            rightValue = rightValue.map { $0 * renderPostGain }
        }

        // The gain always follows the peak so it is already recovered when the limiter is switched
        // back on; the wet mix decides whether that gain is applied, which fades the limiter in/out.
        let peak = max(abs(leftValue), rightValue.map { abs($0) } ?? 0)
        let gain = AudioDSPLimiter.nextGain(
            current: renderLimiterGain,
            peak: peak,
            release: renderLimiterRelease,
            ceiling: renderLimiterCeiling
        )
        renderLimiterGain = gain
        if renderLimiterMix > 1e-6 {
            let mix = min(max(renderLimiterMix, 0), 1)
            let limitedLeft = leftValue * gain
            leftValue += (limitedLeft - leftValue) * mix
            if let currentRight = rightValue {
                let limitedRight = currentRight * gain
                rightValue = currentRight + (limitedRight - currentRight) * mix
            }
        }

        return (
            Float(min(max(leftValue, -1), 1)),
            rightValue.map { Float(min(max($0, -1), 1)) }
        )
    }

    /// 一个声道走完"前置 → 滤波链 → 压缩器"。
    ///
    /// 链上每一段的位置与状态排布都一样（段 × 声道 × 2），所以两种滤波器种类在这里没有分支：
    /// 架式与 peaking 的差别已经落在系数里。
    @inline(__always)
    private static func processChannel(_ input: Double, channel: Int) -> Double {
        var value = input

        for slot in 0..<renderFilterCount {
            let index = renderFilterIndices[slot]
            let stateIndex = index * maxChannels * 2 + channel * 2
            let base = index * coefficientStride
            let b0 = renderCoefficients[base]
            let b1 = renderCoefficients[base + 1]
            let b2 = renderCoefficients[base + 2]
            let a1 = renderCoefficients[base + 3]
            let a2 = renderCoefficients[base + 4]
            let z1 = renderStates[stateIndex]
            let z2 = renderStates[stateIndex + 1]
            let y = b0 * value + z1
            var nextZ1 = b1 * value + (-a1) * y + z2
            var nextZ2 = b2 * value + (-a2) * y
            if abs(nextZ1) < 1e-15 { nextZ1 = 0 }
            if abs(nextZ2) < 1e-15 { nextZ2 = 0 }
            renderStates[stateIndex] = nextZ1
            renderStates[stateIndex + 1] = nextZ2
            value = y
        }

        if renderImpulseTapCount > 0, renderImpulseMix > 1e-4 || renderImpulseTargetMix > 1e-4 {
            let wet = convolve(channel: channel, input: value)
            value += (wet - value) * renderImpulseMix
        }

        if renderCompanderMix > 1e-4 || renderCompanderTargetMix > 1e-4 {
            var envelope = AudioDSPCompander.Envelope(magnitude: renderCompanderEnvelopes[channel])
            let gain = envelope.gain(for: value, parameters: renderCompanderParameters)
            renderCompanderEnvelopes[channel] = envelope.magnitude
            let wet = value * gain
            value += (wet - value) * renderCompanderMix
        }
        return value
    }

    /// 一个声道做一次 FIR（参考实现的指针版，见 `AudioDSPFIR`）。
    ///
    /// 历史缓冲每声道 `2 × impulseCapacity`：写入时同一拍写两份，读第 `i` 个抽头用
    /// `limit + cursor - i`，下标恒在 `1 … 2 × limit - 1`，每抽头省掉一次取模。
    @inline(__always)
    private static func convolve(channel: Int, input: Double) -> Double {
        let limit = impulseCapacity
        let historyBase = channel * limit * 2
        let tapsBase = (renderImpulseStereo ? min(channel, maxChannels - 1) : 0) * limit

        var cursor = renderImpulseCursors[channel]
        if cursor >= limit { cursor = 0 }
        renderImpulseHistory[historyBase + cursor] = input
        renderImpulseHistory[historyBase + limit + cursor] = input

        var accumulator = 0.0
        let readBase = historyBase + limit + cursor
        for index in 0..<renderImpulseTapCount {
            accumulator += renderImpulseTaps[tapsBase + index] * renderImpulseHistory[readBase - index]
        }

        cursor += 1
        renderImpulseCursors[channel] = cursor >= limit ? 0 : cursor
        return accumulator
    }

    /// Direct-form min-phase FIR for the GraphicEQ/AutoEq curve. Both channels share the same taps.
    @inline(__always)
    private static func convolveCurve(channel: Int, input: Double) -> Double {
        let limit = curveCapacity
        let historyBase = channel * limit * 2
        var cursor = renderCurveCursors[channel]
        if cursor >= limit { cursor = 0 }
        renderCurveHistory[historyBase + cursor] = input
        renderCurveHistory[historyBase + limit + cursor] = input

        var accumulator = 0.0
        let readBase = historyBase + limit + cursor
        for index in 0..<renderCurveTapCount {
            accumulator += renderCurveTaps[index] * renderCurveHistory[readBase - index]
        }
        cursor += 1
        renderCurveCursors[channel] = cursor >= limit ? 0 : cursor
        return accumulator.isFinite ? accumulator : input
    }

    private static func markBroken() {
        renderBroken = true
        brokenFlag = true
    }
}

// MARK: - C 桥

/// C 侧在 `SetRenderCallback` 那一拍问：要不要用我们的回调包住它。
///
/// 只要 tap 装好了就返回 1 —— 开关（`dspEnabled`）只决定 render 时处不处理，不决定包不包。
/// 这样"打开 DSP"不必重新等一次音频图重建。
@_cdecl("AuralisAudioDSPShouldWrapCallback")
public func auralisAudioDSPShouldWrapCallback(_ unit: UnsafeMutableRawPointer?) -> Int32 {
    guard let unit else { return 0 }
    AudioDSP.noteWrappedUnit(unsafeBitCast(unit, to: AudioUnit.self))
    return 1
}

/// C 侧的包装回调在调用完原回调之后进来，就地处理 `ioData`。
@_cdecl("AuralisAudioDSPProcess")
public func auralisAudioDSPProcess(_ ioData: UnsafeMutableRawPointer?, _ numberFrames: UInt32) {
    AudioDSP.process(ioData: ioData, numberFrames: numberFrames)
}
