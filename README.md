<div align="center">

<img src="docs/images/icon.png" width="112" height="112" alt="SoundOne 图标" />

# SoundOne · 听一

**[下载 v0.2.4 未签名 IPA](https://github.com/DaMingD/SoundOne/releases/download/v0.2.4/SoundOne-0.2.4-unsigned.ipa)** · [GitHub Releases](https://github.com/DaMingD/SoundOne/releases) · [访问官网](https://soundone.cn/) · [官网源码](Website/)

适用于 iOS 26 及以上版本的 iPhone。安装前需自行重签，SHA-256 校验值见发布页。

**基于 SwiftUI 与 Liquid Glass 打造的原生 iOS 音乐播放器**

聚焦流畅的本地化播放引擎、AutoMix 智能节拍衔接、沉浸式逐字歌词与精细化缓存管理。<br/>
支持**网易云音乐与 QQ 音乐**双平台搜索、音源选择和跨平台连续播放。

<p>
  <img src="https://img.shields.io/badge/Platform-iOS%2026%2B-000000?style=flat-square&logo=apple&logoColor=white" alt="Platform iOS 26+" />
  <img src="https://img.shields.io/badge/SwiftUI-Native-F05138?style=flat-square&logo=swift&logoColor=white" alt="SwiftUI" />
  <img src="https://img.shields.io/badge/Version-0.2.4-FA2D48?style=flat-square" alt="Version 0.2.4" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-GPL--3.0-blue?style=flat-square" alt="License GPL-3.0" /></a>
</p>

[界面预览](#界面预览) · [核心特性](#核心特性) · [本地构建](#本地构建) · [项目结构](#项目结构) · [开发路线图](#开发路线图) · [更新日志](CHANGELOG.md)

</div>

---

## 界面预览

<div align="center">
<table>
  <tr>
    <td align="center" width="33%">
      <img src="docs/images/player.jpg" alt="沉浸式全屏播放器" width="240" /><br />
      <sub><b>沉浸式播放器</b> · 动态流光背景</sub>
    </td>
    <td align="center" width="33%">
      <img src="docs/images/lyrics.jpg" alt="逐字歌词与动态渲染" width="240" /><br />
      <sub><b>逐字歌词</b> · 真实字宽精准高亮</sub>
    </td>
    <td align="center" width="33%">
      <img src="docs/images/discover.jpg" alt="新发现与液体玻璃导航" width="240" /><br />
      <sub><b>新发现</b> · Liquid Glass 悬浮底栏</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="33%">
      <img src="docs/images/roam.jpg" alt="私人漫游模式" width="240" /><br />
      <sub><b>漫游模式</b> · 13 种场景与曲风频道</sub>
    </td>
    <td align="center" width="33%">
      <img src="docs/images/library.jpg" alt="资料库与置顶管理" width="240" /><br />
      <sub><b>资料库</b> · 置顶排序与聚合检索</sub>
    </td>
    <td align="center" width="33%">
      <img src="docs/images/storage.jpg" alt="粒子流动存储圆环" width="240" /><br />
      <sub><b>存储与缓存</b> · 粒子流动空间统计</sub>
    </td>
  </tr>
</table>
</div>

---

## 核心特性

### 双平台听歌
- 在个人中心分别登录网易云音乐和 QQ 音乐。QQ 音乐支持手机号验证码、微信扫码或手机 QQ 扫码，会员权益以所选账号为准。
- 「综合」同时查询两边的歌曲。自动选源时，如果播放失败或只能试听，会尝试另一平台的同一录音。也可手动选择音源。未登录 QQ 音乐时，「播放全部」跳过需要登录的 QQ 曲目。
- 在「资料库」统一查看喜欢的歌曲、歌单、专辑和关注的歌手。每日推荐默认合并两个账号的推荐，可在筛选菜单里选择音源。
- 收藏和播放历史会合并匹配到的同一录音。跨平台添加歌曲到歌单前，可以预览匹配结果。
- 两个平台的歌曲可以加入同一队列。QQ 音乐仅尝试保存确认允许免费下载的音质，在线可播放的歌曲可能无法下载。

### 播放引擎与音频衔接
- **四种衔接模式**：支持关闭、无缝播放（Gapless）、自定义/自适应交叉渐变，以及 **AutoMix 智能衔接**。
- **AutoMix 智能混音**：对本地下载与缓存音频进行前奏/尾奏节拍与 BPM 分析，节拍接近时自动对齐切入并微调播放速度（±2% 保音高）；结合歌词时间轴避让人声重叠，顺序播放专辑时自动保护原始曲目衔接。
- **无感音质切换与响度均衡**：新音源预加载就绪后再无缝切换，完整保留进度与暂停状态，失败时平滑回退原音源；支持渐进式响度均衡（≤0.5 dB/步）与实际档位展示。
- **弱网与中断恢复**：自动处理 Wi-Fi / 蜂窝网络切换时的音质策略与断点续播，兼容来电中断、耳机断开等异常场景。
- **系统级播放集成**：完整同步锁屏、灵动岛、控制中心与耳机线控（含暂停态切歌保持暂停、长按快进/快退），支持为蓝牙耳机与 AirPlay 分别独立校准歌词时间偏移。

### 沉浸式歌词体验
- **精准逐字高亮**：按真实字宽计算高亮进度，解决中英混排偏移问题；长歌词自动换行，高亮跨行平滑跟随。
- **双语与音译排版**：原文、罗马音与译文独立分行显示，支持点击跳转与可视区域按需渲染。
- **自然滚动交互**：基于每句真实高度计算惯性滚动与边缘回弹；手动浏览时暂停则保持位置，播放中停止操作 3.5 秒自动归位。

### 发现、漫游与音乐详情
- **主页与每日推荐**：按时段呈现主页音乐专题、官方每日推荐（保留原始顺序）与风格推荐，支持换一批、批量加歌单与批量下载。
- **新发现**：沉浸式专辑头图、地区筛选、新歌速递、新专辑与热门艺人分页浏览。
- **漫游模式**：覆盖私人漫游、探索新歌、熟悉旋律、心动模式、相似漫游及 13 个场景/曲风频道，支持查看漫游记录与逐首恢复已跳过曲目。
- **专辑、艺人与评论区**：支持专辑制作人员按曲目查询、多碟专辑独立分碟播放、艺人 MV 分页浏览，以及支持点赞、回复、删除与时间跳转的完整楼中楼评论体验。

### 资料库、队列与离线存储
- **资料库管理**：支持歌单/专辑/艺人置顶与自定义排序、最近添加汇总、全部歌曲去重聚合、资料库内深度搜索与批量管理。
- **播放队列**：支持队列搜索内多选，批量「接下来播放 / 移到末尾 / 下载 / 加入歌单」，移除、排序与清空均支持一键撤销并保留当前播放进度。
- **边听边缓存与账号隔离**：复用播放器实际读取的音频片段，支持 250 MB ～ 10 GB 缓存上限、LRU/FIFO 自动清理、独立歌词缓存与按账号完全隔离。
- **下载管理与离线播放**：重启保留下载队列、断网自动等待并恢复续传，支持搜索、四种排序、批量清理与已验证账号的离线读取。

---

## 技术栈与环境要求

| 项目 | 说明 |
| --- | --- |
| 开发语言 | Swift 5 / SwiftUI / AVFoundation / MediaPlayer |
| 系统要求 | iOS 26.0 及以上（适配 Liquid Glass 原生视觉体系） |
| 工程管理 | XcodeGen（[project.yml](project.yml)）+ Xcode 工程 |
| 测试覆盖 | XCTest 单元测试（`ServiceTests`）+ UI 自动化测试（`WelcomeTests`） |

---

## 本地构建

### 1. 环境准备
- macOS 与支持 iOS 26 SDK 的 Xcode
- 可选安装 [XcodeGen](https://github.com/yonaskolb/XcodeGen)（如修改了 `project.yml`）

```bash
brew install xcodegen
```

### 2. 克隆仓库并打开工程

```bash
git clone https://github.com/DaMingD/SoundOne.git
cd SoundOne
open MusicStudio.xcodeproj
```

> 若修改了 [project.yml](project.yml)，可先执行 `xcodegen generate` 重新生成工程文件。

### 3. 配置签名并运行
1. 在 Xcode 中选中 `MusicStudio` Target → **Signing & Capabilities**。
2. 将 **Team** 设为你的 Apple ID / 开发者团队，并按需修改 **Bundle Identifier**（默认 `dev.daming.MusicStudio`）。
3. 选择 iPhone 模拟器或真机，按 `⌘ + R` 编译运行。

### 4. 运行自动化测试

```bash
xcodebuild test \
  -project MusicStudio.xcodeproj \
  -scheme MusicStudio \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro'
```

---

## 项目结构

```text
SoundOne/
├── Website/                # SoundOne 官网源码（soundone.cn）
├── Music/                  # 主应用源码（SwiftUI 界面与核心引擎）
│   ├── App.swift           # 应用入口与主导航
│   ├── Player.swift        # 播放状态机与核心调度
│   ├── AutoMix.swift       # 节拍 / BPM 分析与智能混音衔接
│   ├── ListeningCache.swift# 边听边缓存与分段复用引擎
│   ├── PlaybackResolver.swift # 音源解析与降级策略
│   ├── PlaybackQuality.swift  # 音质档位、响度均衡与输出设备管理
│   ├── RichLyrics.swift    # 逐字歌词解析与字宽渲染排版
│   ├── NowPlayingCenter.swift # 锁屏、灵动岛与线控集成
│   ├── Downloads.swift     # 离线下载队列与文件完整性校验
│   ├── Storage*.swift      # 存储统计、清理策略与粒子圆环
│   ├── Library*.swift      # 资料库、置顶排序与聚合索引
│   ├── Home.swift / Discover.swift / Roam.swift # 主页、新发现、漫游
│   ├── AlbumPage.swift / ArtistPage.swift / Comments.swift # 详情与评论
│   ├── Profile.swift       # 个人中心、设置与公告版本检查
│   ├── QQAccount.swift / QQCatalog.swift / QQLibrary.swift # QQ 音乐账号、曲库和资料库
│   └── NetEase.swift / Cloud*.swift # 网易云音乐服务与账号会话
├── ServiceTests/           # 单元与集成回归测试（播放、缓存、队列、歌词等）
├── Tests/                  # UI 自动化测试
├── Server/                 # 轻量云端公告与版本检查 Nginx 配置模板
├── Support/                # Info.plist 等工程支持文件
├── docs/images/            # 文档展示用压缩预览图与图标
└── project.yml             # XcodeGen 工程描述文件
```

---

## 开发路线图

- [x] **核心播放引擎**：无缝播放、交叉渐变、AutoMix 智能节拍衔接、渐进响度均衡
- [x] **缓存与下载体系**：边听边缓存、歌词缓存、粒子存储圆环、账号隔离与断点恢复
- [x] **完整内容浏览**：主页专题、每日推荐、新发现、13 场景漫游、资料库置顶与楼中楼评论
- [x] **硬件与系统集成**：锁屏 / 灵动岛同步、耳机线控、蓝牙 / AirPlay 独立歌词偏移校准
- [ ] **轻量云端服务**：HTTPS 公网部署、应用内公告中心、版本检查与歌词校准同步
- [ ] **音频增强与个性化**：多段均衡器（EQ）、定时关闭、自定义歌单封面上传
- [x] 支持 QQ 音乐、跨平台统一搜索与音源切换
- [ ] 合并展示两个平台的个人歌单与收藏

---

## 参与贡献

欢迎提交 Issue 反馈问题、提出建议或直接提交 Pull Request，详细规范请查看 [贡献指南](CONTRIBUTING.md)。

---

## 免责声明

- 本项目为开源个人技术研究与学习项目，旨在探索原生 SwiftUI 音频播放架构与交互设计。
- 本项目**不内置、不存储、不分发任何受版权保护的音频内容**，也不提供任何形式的付费破解或会员绕过功能；所有在线音频与数据均需通过用户自有平台账号按平台规则获取，相关版权归原平台及版权方所有。
- 用户的登录凭证、播放记录与本地下载均仅保存在用户个人设备本地。
- 请在遵守所在地法律法规与对应平台服务条款的前提下使用本项目。

---

## 开源协议

本项目基于 [GNU General Public License v3.0 (GPL-3.0)](LICENSE) 协议开源。基于本项目的二次开发或衍生分发须遵循相同协议保持开源。
