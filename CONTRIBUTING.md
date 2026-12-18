# 贡献指南

感谢你关注并希望参与 **SoundOne · 听一** 的建设！

## 提交 Issue

在创建新 Issue 前，请先搜索是否已有类似反馈。

- **反馈 Bug**：请使用 [Bug 报告模板](.github/ISSUE_TEMPLATE/bug_report.yml)，尽量写明设备型号、iOS 版本、应用版本与稳定复现步骤。
- **功能建议**：请使用 [功能建议模板](.github/ISSUE_TEMPLATE/feature_request.yml)，描述使用场景与期望效果。

## 提交 Pull Request

1. Fork 本仓库并基于 `main` 创建功能分支（例如 `feat/eq-presets` 或 `fix/lyrics-offset`）。
2. 保持改动范围聚焦，尽量一次 PR 只解决一个独立问题或完成一项功能。
3. 遵循项目现有 SwiftUI 代码风格与架构分层，不要将个人签名 Team ID、Cookie、Token、`.ipa` 或临时构建产物提交到仓库。
4. 如修改了核心播放、缓存、队列或解析逻辑，请补充或更新 `ServiceTests/` 中的单元测试，并确保全部测试通过。
5. 提交 PR 时请按模板说明改动背景、实现思路与测试验证结果。

## 本地测试

```bash
xcodebuild test \
  -project MusicStudio.xcodeproj \
  -scheme MusicStudio \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro'
```

## 开源协议

向本仓库提交贡献即表示你同意将你的贡献按照仓库的 [GPL-3.0 协议](LICENSE) 进行授权。
