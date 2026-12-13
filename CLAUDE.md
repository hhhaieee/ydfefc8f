# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## 仓库注意事项

- 更新版本前，检查项目 Github 该版本是否已经发布 Release，若未发布则继续在当前版本写。
- 更新版本要同时递增 `pubspec.yaml` 的版本号与构建号。
- 更新内容写在 `CHANGELOG.md` 。标题为完整版本号（如 `## 0.2.72+79`），每个版本的更新日志不得超过3500字。
- 每条更新日志只需简单描述，不需要具体的说明。
- 未验证的改动标为开发快照，提醒用户在对应平台进行实机测试，验证通过后，移除标记。
- 不新增解释性代码注释，必要的编译或工具指令除外。采用清晰命名和模块边界。
- 不为UI类内容编写单元测试，直接叫用户打开实际界面查看。
- 合并外部 PR 时，先用 `git merge --no-ff` 把 PR 原提交原样合进本地 `main`，合并提交只解决冲突（如 `CHANGELOG.md` 同版本标题去重），不改 PR 内容；需要的修订另起提交。不用 cherry-pick、squash 或 amend PR 提交，保证推送后 GitHub 将 PR 显示为 Merged。
- 提交并发版推送后，主动用仓库 remote 中配置的 GitHub token 通过 API 手动触发 `Build app packages` 工作流（`workflow_dispatch`：该工作流仅支持手动触发，push 不会自动构建）。触发后告知用户构建号与对应提交 SHA 即可；不监控构建进度、不下载产物，用户自行查看结果并下载 IPA。

## 站源

本体仅内置 `红果` 站源，站源是运行时加载的 JS 模块，由 GitHub 组织 `guoapp-modules` 统一管理。
