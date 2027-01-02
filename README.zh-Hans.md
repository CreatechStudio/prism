<p align="center"><img src="design/icon.png" width="128" alt="Unsung"></p>

# Unsung

[English](README.md) · 简体中文

去掉任何声音里的人声。

Unsung 是一款 Mac 上的实时音轨分离软件，能在播放的同时去掉任何音频里的人声。无论是 Spotify、Apple Music、YouTube 还是其他 App，都可以关掉歌手的声音，只留下音乐。

**[下载 Mac 版 Unsung](https://github.com/CreatechStudio/unsung/releases/latest/download/Unsung.dmg)** · macOS 26 或更高版本 · Apple 芯片

Unsung 由 Createch Intelligence 制作，1.1.10 及更早的版本名为 Prism。它最初是 [Matt Falconer 的 Prism](https://github.com/mattfalconer/prism) 的一个分支，后来加入了保存歌曲、打开音频文件，以及与你听到的声音同步的歌词。Unsung 没有经过 Apple 公证，因此 macOS 第一次会拒绝打开它。这时请前往“系统设置”›“隐私与安全”，然后选择“仍要打开”。

**Unsung 与 SoundSource、FineTune 等音频控制软件不兼容。** 它们可能会在 Unsung 的混音之外再播放一遍原声。启用 Unsung 时，请退出这些软件，或在它们的设置中同时排除 Unsung 和你正在听的 App；如果来源是“Mac 的所有声音”，就只能退出它们。Unsung 认识的这类软件正在运行时，它会提示你。

## 预设

- **原曲：** 歌曲原本的样子。
- **伴奏：** 除人声以外的所有声音。
- **卡拉 OK：** 人声调低，只留一点作为引导，由你来主唱。
- **清唱：** 只有人声。
- **节奏：** 只有鼓和贝斯。

每个声部也可以单独调节音量、静音或独奏。“保存混音”会把你调好的混音存为预设，聆听和保存歌曲时都能用。要删除它，请按住 Control 键点按。

## 节拍器

打开声部下方的“节拍器”，Unsung 就会找出正在播放的音乐的拍子并跟着打拍，每小节第一拍的声音更高。歌曲速度变化时，它也会跟着变；没有把握时，它不会出声。拖移可以调节节拍声的音量。

它有时会判断错，最常见的是快了或慢了一倍，或者把别的拍子当成了第一拍。点按旁边的按钮可以更正：拍号、速度减半或加倍、小节从哪一拍开始，这些只对当前歌曲有效；节拍声的偏移则对所有歌曲有效。

同一处还有“歌词前数拍”：在歌手开口前，以及较长的间奏之后，会有语音用英语数出最后一个小节，就像乐手在耳返里听到的 one, two, three, four。它需要歌曲带时间的歌词，因此只适用于 Spotify 和 Apple Music。

## 保存歌曲

Unsung 每次打开时都会问你要不要保存歌曲：每首都存、只存这一首，或者不保存。之后想更改，请点按面板底部的保存按钮，在那里还可以勾选要保存的内容：伴奏、卡拉 OK、清唱、节奏，或你自己的预设。歌曲会存到 `Music/Unsung`（如果已经有 `Music/Prism`，就存到那里）或你选择的文件夹，格式为 Apple 无损，每首歌一个文件夹。

- **Spotify 和 Apple Music：** Unsung 从头到尾听完一首歌后，会以歌名保存它。中途才开始听或跳着听的歌不会保存，“只存这一首”可以让它从头播放。
- **其他 App：** Unsung 无法得知正在播放哪首歌，因此会按开始时间保存每一段声音。
- **音频文件：** 把文件拖到窗口上，或在来源菜单中选择“打开音频文件…”，就能通过 Unsung 播放。选择“立即保存”可以一次分离整个文件。

勾选“加入节拍器”后，保存的歌曲会带有节拍声，开启“歌词前数拍”时也会带有数拍的语音，单独存成名称里带 `+ Metronome` 的文件。播放过程中所做的更正对整首歌都有效。

Unsung 不会覆盖已经保存的文件。

## 歌词

Unsung 的播放会延迟几秒，所以“音乐”里的歌词会比你听到的快。点按面板顶部的对话气泡，窗口中的面板旁边就会显示与 Unsung 同步的歌词。从菜单栏的面板打开时，窗口中只有歌词，点按右上角的推子按钮可以显示其余部分。点按某一行可以跳到那里。如果只是滚动而没有点按，几秒后会回到你正在听的那一行。

- **Apple Music：** “音乐”获取歌词后，Unsung 会显示 Apple 自己的逐字歌词。如果没有出现，请在“音乐”中打开歌词。用 CleanMyMac 等清理工具清除缓存后，需要退出“音乐”再重新打开。
- **Spotify，或没有 Apple 歌词时：** 歌词来自公共歌词库 [LRCLIB](https://lrclib.net)。歌词内容或时间可能有误，因此角落里会有一个 ⓘ 提示。

## 共享屏幕

共享屏幕并传出声音时，对方除了 Unsung 的混音，还会听到原声：macOS 允许 Unsung 让原声不从扬声器播放，但无法让其他 App 录不到它。有两种办法可以避免。

**开会时，无论用什么 App 播放：** 在 ⋯ 菜单中打开“提供会议用的麦克风”，然后在会议里把麦克风选为“Unsung 麦克风”。它会传出你的声音（来自“系统设置”中选定的麦克风，也可以在 ⋯ 菜单的“你的麦克风”中指定），以及音量稍低的 Unsung 混音。如果不想传出你的声音，只传混音，请在那里选“无”。共享屏幕时不要共享电脑声音，否则原声又会传出去。

- 外放时，Unsung 会从麦克风收到的声音里去掉自己播放的音乐。它需要一两秒来适应你的房间，戴上耳机效果更好。
- 如果会议软件有“音乐模式”或“原声”之类的选项，请打开它，否则音乐可能会被当作噪音消除。
- 会议软件可能会请求录制这台 Mac 的音频，请允许，否则这个麦克风没有声音。
- 对方只会听到你在 Unsung 中选定的来源。如果要同时传出多个 App 的声音，请选择“Mac 的所有声音”：会议软件会被自动排除，其他人不会听到自己的回声。加入会议时，音乐会停几秒。
- 如果是在浏览器里开会，请用其他 App 或浏览器播放音乐，因为 Unsung 无法分辨同一个浏览器里的会议和音乐。
- 刚加入飞书会议时，如果飞书提示找不到麦克风，请等一两分钟，不需要让它重启音频引擎。
- 只有当其他 App 正在使用这个麦克风时，Unsung 才会聆听你自己的麦克风。退出 Unsung 后它就会消失，请先在会议中换成别的麦克风。

**使用 Apple Music 时，共享电脑声音也可以：**Unsung 会把“音乐”自身的音量压到接近零，再把音量补回来，所以你听不出区别，而录制的声音里几乎没有原声。如果不想让 Unsung 改动“音乐”的音量，请在 ⋯ 菜单中关闭“共享屏幕时不传出‘音乐’的原声”。关闭这个选项或退出 Unsung 后，“音乐”的音量会恢复原样。

## 使用须知

- Unsung 支持 Spotify、Apple Music、YouTube、TIDAL、Deezer、Amazon Music、Safari 和 Chrome。你也可以在来源菜单中用“选取 App…”选择其他 App，或用“Mac 的所有声音”处理这台 Mac 播放的一切声音。
- Unsung 需要下载一次 700 MB 的数据才能分离音乐。之后无需联网也能使用，你播放的内容都不会上传。打开歌词或节拍器选项时，以及使用“歌词前数拍”时，Unsung 可能会把歌名、艺人、专辑和时长发送给 LRCLIB 来查找歌词。Unsung 每天检查一次更新。
- 播放会比原声延迟几秒：约 2 秒（灵敏）、4 秒（均衡）或 8 秒（录音室）。
- 关闭窗口后，Unsung 会继续在菜单栏中运行。如果也不想在程序坞中看到它，请在 ⋯ 菜单中打开“窗口关闭时隐藏程序坞图标”。同一菜单中的“打开主窗口”可以让窗口和图标都回来，右键点按菜单栏图标也能找到它。
- Unsung 有英文、简体中文和繁体中文界面，跟随 Mac 的语言。保存的文件始终使用英文名称，这样无论用哪种语言，Unsung 都能找到它们。

## 工作原理

- Unsung 通过 Core Audio 进程采集（process tap）获取所选 App（或整台 Mac）的声音，同时让原声静音，改为播放自己的混音。
- `Packages/StemSeparation` 用 MLX 在 GPU 上把声音分离成六个声部：模型是 BS-Roformer，由 `StreamingSeparator` 以落后实时几秒的方式运行。在“灵敏”和“均衡”模式下，模型会记住最近六秒的计算结果，不必重新计算，因此每一步可以更短。
- 混音器应用预设，以及每个声部的音量、静音和独奏，然后播放结果。
- 节拍器利用同样的几秒延迟提前听到音乐：随 Unsung 附带的小模型 [Beat This!](https://github.com/CPJKU/beat_this) 找出拍点，再据此跟踪速度和小节。
- 首次运行时，Unsung 会下载公开的 BS-Roformer SW 模型（699 MB），校验 SHA-256，再转换成 MLX 权重，存放在 `~/Library/Application Support/Prism/Models`。

## 自行构建

你需要一台 Apple 芯片的 Mac、macOS 26、带有 Metal Toolchain 的 Xcode 26（`xcodebuild -downloadComponent MetalToolchain`）以及 [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`）。

```sh
git clone https://github.com/CreatechStudio/unsung
cd unsung/Prism
xcodegen generate
open Prism.xcodeproj
```

然后运行即可，不需要 Apple 开发者账户。Unsung 第一次聆听某个 App 时，macOS 会询问是否允许采集它的声音。

要运行测试，请按 ⌘U。测试不会发出声音，也不需要模型。

`Packages/StemSeparation` 是一个独立的 Swift 包。其中需要模型的测试会从环境变量读取文件路径，详见 `StemSeparationTests.swift` 开头的说明。

## 许可证

Unsung 是自由软件，以 GNU 通用公共许可证第 3 版（GPL v3.0）发布，详见 [`LICENSE`](LICENSE)。所用代码的致谢见 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md)。

## 社区友情链接

[LINUX DO](https://linux.do/)
