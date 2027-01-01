# Credits

The following projects shaped this one. Some of their code was modified to fit; some only provided the approach or a protocol detail — each entry says which, because the difference matters for licensing.

Auralis is independently maintained under its own product direction. It is
still a GPL-3.0 derivative project: the public brand is new, while code and
technical work inherited from the Eevee project family and other credited
projects remain attributed below.

## Upstream

- **EeveeSpotify** — created by [whoeevee](https://github.com/whoeevee), and the project this fork descends from: the tweak, its entry into Spotify and the release packaging all started there. GPL-3.0.
- **[EeveeSpotifyReincarnated](https://github.com/SideloadLabs/EeveeSpotifyReincarnated)** — the fork this build sits on. It supplies the Spicy Lyrics provider, the in-app logging and the log export. Several other pieces are ported or rewritten from it — the file comments name the source in each case:
  - `Pages/Theme.swift` → the AMOLED palette and accent colour (`Design/Theme.swift`);
  - `Player/PlayerDeclutter.x.swift` → the Now Playing card declutter (`Player/PlayerDeclutter.x.swift`);
  - `Shared/Helpers/PerfMeter.swift` → the layout-pass timing meter;
  - `Sources/AuralisC/ColorSwap.m` → the theme colour swizzles, carried over as-is (its own header still says so);
  - `Flags/RemoteFlagsHooks.x.swift` → the remote-flag page, and the curated flag keys in `docs/reverse-engineering/flag-table.txt`;
  - the Lrclib transport hardening, and the "persist both copies" behaviour in `SpotifyResponsePatcher`;
  - the Premium unlock configuration, the anti-logout keys, the round-artwork switch and the Instagram destination experiment.
- The Settings page arrangement follows the upstream one where the source says so (`EeveeExtrasSettingsView`, `EeveeFlagBrowserView`).

## Bundled dependencies

- **[XMLCoder](https://github.com/MaxDesiatov/XMLCoder)** (MIT, © Shawn Moore and XMLCoder contributors) — vendored under `Sources/Auralis/Dependencies/XMLCoder` and used by `PetitLyricsRepository` to decode PetitLyrics XML. The MIT notice is retained in each source file.
- **[apple/swift-protobuf](https://github.com/apple/swift-protobuf)** (Apache-2.0 with the Runtime Library Exception, © Apple Inc. and contributors) — the generated `*.pb.swift` models under `Lyrics/Models` and `Premium/Models/Protobuf` are produced by it, and `Tools/SwiftProtobufBuild/build-auralis-swiftprotobuf.sh` compiles its runtime (1.29.0 by default) into `AuralisSwiftProtobuf.framework` for injection. The module is renamed only to avoid colliding with the copy Spotify already loads.
- **[fishhook](https://github.com/facebook/fishhook)** (BSD-3-Clause, © 2013 Facebook, Inc.) — vendored unchanged under `modules/fishhook`; it backs the symbol rebinding used by the main tweak's audio tap probe and by `modules/zxPluginsInject`. The BSD notice is retained in its source files.
- **Orion.framework** — the hooking runtime injected into the IPA builds. The `.deb` declares the `dev.theos.orion` dependency; the prebuilt framework is taken from the `Orion.zip` published with SideloadLabs/EeveeSpotifyReincarnated v6.6.4 and mirrored in `zbzxbg/es-build-tools`.

## Lyrics

- The Spicy Lyrics lyrics provider, as well as the logging and export functionality, comes from [SideloadLabs](https://github.com/SideloadLabs/EeveeSpotifyReincarnated).
- The AMLL source and the TTML pipeline the word-by-word renderer is built on follow [amll.dev](https://amll.dev) and the [amll-dev](https://github.com/amll-dev) projects. The TTML parser and mapper here are our own Swift (`AmllTtmlParser.swift`, `AmllLyricsMapper.swift`).
- The Apple Music official TTML source (Settings → Experiments) follows [apple-music-downloader](https://github.com/zhaarey/apple-music-downloader) for finding the web player's developer token (`internal/amp-api/token.go`), and [Manzana-Apple-Music-Lyrics](https://github.com/dropcreations/Manzana-Apple-Music-Lyrics) for the songs/lyrics endpoints (`api/api.py`).
- NetEase's lyric source search logic is based on the following projects:
  - [NeteaseCloudMusicApi](https://github.com/Binaryify/NeteaseCloudMusicApi)
  - [Lyricify Lyrics Helper](https://github.com/WXRIW/Lyricify-Lyrics-Helper)
  - [163MusicLyrics](https://github.com/jitwxs/163MusicLyrics)
- The QQ Music and KuGou endpoints (`Providers/Web/QQMusic`, `Providers/Web/KuGou`) follow [Lyricify Lyrics Helper](https://github.com/WXRIW/Lyricify-Lyrics-Helper).
- The KuGou (KRC) and QQ Music (QRC) decryption follows [LDDC](https://github.com/chenmozhijin/LDDC) (`core/decryptor/`) and [pyqdes](https://github.com/naiyQAQ/pyqdes) for the key bytes and the order of the DES steps. The KRC unpacking here is our own Swift (`KrcText.swift`).
- **QQ Music's `QrcDES.swift` is a Swift translation** of [L-1124/QQMusicApi](https://github.com/L-1124/QQMusicApi)'s `qqmusic_api/algorithms/tripledes.py` (GPL-3.0-only), which in turn documents its origin in the C# [WXRIW/QQMusicDecoder](https://github.com/WXRIW/QQMusicDecoder). QQ does **not** use standard 3DES: its S-box S4 has `10` where the standard table has `1`, and its PC-2 step indexes the D half from `- 27` instead of `- 28`. That is why CommonCrypto's `kCCAlgorithm3DES` never decrypts this data. The S-box table and the three position permutations were generated from that Python source by script rather than retyped.
- The LRC.RED and Unison endpoints came to us by way of [Taurus](https://github.com/samj-exe/taurus); the implementations — candidate gates, response handling, parse path — are our own, written against each service's public API. See the note on PolyForm Strict below.
- Unison's public protocol documentation lives in [better-lyrics/unison](https://github.com/better-lyrics/unison) (AGPL-3.0). The client here is an independent implementation of that public protocol, not a port of the project's code.
- PetitLyrics, Musixmatch, LRCLIB and Genius are spoken to over the services' own public endpoints.
- **LRC.RED serves both the index and the text.** `GET https://lrc.red/api/v1` returns hits whose `lyricsUrl` points at `https://lrc.red/s/<isrc>.ttml`, so the TTML body of a hit comes from [lrc.red](https://lrc.red). That is why a result is credited to lrc.red — in the artist line, in the `providedBy` line of the injected payload, and as a tappable link. Its terms also ask every request to say who is calling, so both the search and the body request carry an identifying `User-Agent` (app name, repository URL) instead of a browser one.
- **[MeloX](https://github.com/youshen2/MeloX)** (GPL-3.0) — many files under `Sources/Auralis/Lyrics/AppleMusic` are ports or rewrites of MeloX's Apple Music-style lyrics renderer and timing models: the word-by-word text pipeline, glow and highlight rendering, spring and focus motion, the interlude timeline and breathing dots, line fitting and the related typography/settings types. Each ported file names its MeloX source path in its header. MeloX was also the inspiration for the karaoke lyrics and interludes.

## SponsorBlock

- **[SponsorBlock](https://sponsor.ajay.app)** — the community segment database and API that the in-app skipper reads, submits to and votes on.
- **[Spot-SponsorBlock-Extension](https://github.com/Spot-SponsorBlock/Spot-SponsorBlock-Extension)** — the endpoint shapes and the Spotify `service` identifier in `SponsorBlockAPI.swift` follow this extension. The module is part of the code inherited from EeveeSpotifyReincarnated, and fixes from that project's 7.6.0 release are carried in the port.

## Audio

- **[Vitrine](https://github.com/My-Name-Is-Jeff/vitrine)** (GPL-3.0) — three parts of the audio stack build on it:
  - the speed & pitch engine under `Sources/AuralisC/SpeedPitch` is based on Vitrine's speed & pitch feature as of commit `f6f519b` (which took it from spoti.pw) and is maintained here independently since;
  - the multiband compander and analog-style saturation in `Audio/AudioDSPEffects.swift` follow Vitrine's `AudioEffects` (GPL-3.0, by Vojtěch Škopek and contributors), rewritten for Swift; the tube stage follows the idea in `SGDSPDynamics.m`;
  - the karaoke vocal-separation Core ML models are downloaded at runtime from the `My-Name-Is-Jeff/vitrine-sing` repository on Hugging Face.
- **[AutoEq](https://github.com/jaakkopasanen/AutoEq)** (MIT, © Jaakko Pasanen) — the headphone library reads AutoEq's published `results` index and GraphicEQ lines, and the ParametricEQ/GraphicEQ parser follows the formats AutoEq emits. The audio tests include real AutoEq results.
- **[libbs2b / bs2b](https://bs2b.sourceforge.net/)** (MIT, © 2005 Boris Mikhaylov) — the headphone crossfeed in `Audio/AudioDSPFilters.swift` follows bs2b's low-pass/high-boost design and its presets, reimplemented in Swift.
- **Freeverb** (Jezar at Dreampoint, public domain) — the reverb in `Audio/AudioDSPEffects.swift` follows the Freeverb network: eight damped comb filters in parallel and four all-pass filters in series per channel.
- **RBJ Audio EQ Cookbook** (Robert Bristow-Johnson) — the biquad coefficient formulas used for peaking, shelving, low-pass and high-pass filters.

## Lock screen

- The moving artwork comes from the services' own data, never from a file we ship: Spotify's **Canvas** (the `canvas.url` in track metadata, which the player only fills while Spotify's `canvas_enabled` flag is on) and Apple Music's **editorial video** (the album-level `editorialVideo` objects from `amp-api.music.apple.com`, read with the same web-player developer token credited above — Apple hangs them on albums, so a single often has none).
- Everything that is drawn or muxed is ours: the per-line lyric clip (`LyricClipRenderer`), the crop/transcode step (`AnimatedArtworkVideo`) and the hand-rolled HLS reassembly (`HLSVideoDownloader`).
- How a lyric clip reaches the lock screen — one clip per line, a fresh `artworkID` per line, the quarter-second GCD tick, the clock derived from elapsed time and rate, and the now-playing rewrite on each line — follows Taurus, reimplemented from scratch. See below.
- The opt-in locally generated cover loop (`LockScreen/LockArtworkStudio.swift`) is ported from [EeveeSpotifyReincarnated](https://github.com/SideloadLabs/EeveeSpotifyReincarnated) (`c81316b`, GPL-3.0): Vision subject lift, the 12 s parallax loop with shadow and rim, and the HEVC writer are upstream's. In this fork it is a third fallback after Canvas and Apple Music's editorial video, with its own settings key and cache namespace.

## Taurus (PolyForm Strict 1.0.0)

`Taurus` 0.60.5 is licensed under **PolyForm Strict 1.0.0**, which does not permit distributing modified or derivative versions. **No Taurus source code was copied or translated into this repository.** What was taken is the *approach*, reimplemented from scratch in Swift:

- which provider each of its lyrics sources talks to, and the "word timing first, then closest length" ordering behind the LRC.RED pick (`BiniLyricsRepository.swift`);
- the "ask in order, keep the finest timing, stop once something is timed" walk behind **Auto Select** (`LyricsAutoSelect.swift`);
- how it finds a playlist page's header when the page has none of the usual landmarks — by the view controller's class name rather than by an accessibility id (`EntityPageHeader.playlistHeaderRoot`, `EntityPageHeaderHooks`);
- the pointer that `TranslationSession` has a public initializer from iOS 26, which is what makes on-device translation usable outside SwiftUI (`OnDeviceLyricsTranslation.swift`);
- the lock screen's delivery mechanism: the clip handed over through `MPMediaItemAnimatedArtwork`, the new `artworkID` per line (the system only re-fetches when the ID changes), the quarter-second GCD tick (a run-loop timer gets throttled once the screen locks), the clock built from `elapsedPlaybackTime` and the playback rate, and the now-playing rewrite on every line change (`LockScreenLyricsController.swift`, `LyricClipRenderer.swift`). Its `LockScreenLyrics/` files were read for the mechanism only;
- the sleep timer: a GCD countdown against an absolute deadline, pausing only when something is actually playing, and coexisting with Spotify's own episode timer (`Playback/SleepTimer.swift`);
- its full takeover of the player menu (`Redesigned/Player/PlayerMenu.x`) was read and deliberately **not** adopted; the lyrics-offset row is appended as a table footer instead (`PlayerMenuOffsetRow.x.swift`);
- the page field's colour mapping — keep the hue, clamp perceptual lightness, lift the chroma and cap it, then walk the chroma down until the colour is inside sRGB (`CoverPalette.swift`). The OKLab transform itself is Björn Ottosson's published formula; the axes and the gamut walk are the part that follows its `SGRPalette`. The ceilings are ours: 0.41 for album / playlist pages and 0.68 for artist pages, where Taurus uses 0.34 for both.

All of the above was read from a locally supplied copy for reference only. If a rights holder disagrees with this use, open an issue and it will be reworked or removed.

## Look and feel

- **[spoti.pw](https://spoti.pw)** — the liquid glass look, and the code several screens were built from: the Home header (`Redesigned/Home/HomeHeader.x`), library rows (`Redesigned/Library/LibraryRows.x`), the Home shortcut tiles (`Redesigned/Home/HomeTiles.m`), the album / playlist field (`Redesigned/Playlist/PlaylistHeader.x`, `PlaylistField.x`, whose `SGRField` constants gave us the "fade to black from 55%" recipe), and the Now Playing background on the iOS 27-style player (`Redesigned/Player/PlayerField.x`). Code from v0.21.1 and earlier is GPL-3.0 (© Vojtěch Škopek); the licence text is `LICENSE` in the repository root. v0.22.0+ is PolyForm Strict: none of its source code was read or reused.
- **[kumone](https://github.com/missuo/kumone)** — the Now Playing side, at the level of actual layout, not just inspiration: the backdrop recipe (colour field → white radial glow from the top-left → 35% black at the bottom, 0.8 s crossfade between tracks, `endRadius: 700`), the lyrics block's spacing and its clearance above the progress bar, and the bare-glyph transport controls (`Player/NowPlayingBackdrop.swift`, `NowPlayingMetrics.swift`, `NowPlayingLyricsPlate*.swift`). kumone is LGPL-3.0 / GPL-3.0, compatible with this repository's GPL-3.0.
- **[PaletteKit](https://github.com/2dubu/PaletteKit)** (MIT) and the **AndroidX Palette** library (Apache-2.0) — the *approach* behind the cover-to-field-colour step (`CoverPalette.swift`): quantise the cover, merge colours that look alike, score the clusters on population, lightness and chroma, then map the winner into the page's range. Neither library is linked, and no code from either is copied; the quantiser here is a 5-bit histogram with OKLab merging, and PaletteKit's own description of its pipeline (a Wu quantiser into OKLab swatches, with the swatch roles coming from Android's Palette) is the shape this follows.

## Design references (no code)

- **Apple Music (Apple Inc.)** is the *look* these screens aim at — the Now Playing page (the iOS 27 arrangement: full-bleed cover, title under its lower edge, progress right below), the artist page, the Home header and the Library. What was taken is the arrangement and the type scale; no Apple code is involved, and the implementations are either our own or the spoti.pw / kumone code named above.
