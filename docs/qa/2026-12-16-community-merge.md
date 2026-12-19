# 从未收藏的社区笔记进入 Merge

在本机 iOS 模拟器和真实回环 Go API 上使用合成账号与受控模型。读卡、关联、编辑、任务和提交均经过产品接口。测试代理仅记录请求及故障，未替换后端写入。

## 准备与入口

在独立测试库中，U 拥有私密 A，C 是另一作者已同步、允许处理的公开文字笔记。另用两位作者的 B、C 在 Web 多选生成 D。为 Web 编辑后的作品保留能唯一定位的正文首段。测试凭据只放在本机私有临时文件中。

通过 `xcodebuild` 运行 `ArcNoteUITests` scheme 下 [ArcNoteUITests.swift](../../ArcNoteUITests/ArcNoteUITests.swift) 的以下用例。测试进程环境变量在命令行加 `TEST_RUNNER_` 前缀。

- `CHORAI_API_BASE_URL` 使用带显式端口的 127.0.0.1 地址。`CHORAI_UI_TEST_COMMUNITY_MERGE` 指向 MergeJourneyFixture。字段为 url、token、actor_id、sources、four、reuse_id。sources 依次为 C、A，文字用例可给 four 空数组、reuse_id 空字符串。
- `CHORAI_UI_TEST_MERGE_OTHER` 指向同一服务的另一账号配置，字段为 url、token、actor_id。
- `CHORAI_UI_TEST_WEB_MERGE_ID` 和 `CHORAI_UI_TEST_MERGE_ORIGIN` 分别给出待验证的作品与允许打开的来源，重复运行以验证 B 和 C。失权验证时额外传入 `CHORAI_UI_TEST_HIDDEN_ORIGIN`。

## 结果

| 用例 | 检查 |
| --- | --- |
| `testCommunityMergeCanReturnToUncollectedNoteWithoutWriting` | 已手动关联的 C 仍没有收藏或点赞。初始只有 C，提交不可用，取消返回 C。没有任务或互动写入。 |
| `testCommunityMergeFromUncollectedNote` | 直接进入 C，手选 A。核对实际请求顺序、唯一提交、COMMITTED 和私密作品。Web 依次打开了 A 和 C。 |
| `testCommunityMergeLibraryOpensSource` | Web 编辑的 C + A 作品按正文逐行核对。另对 B + C 的作品从本人库分别进入两个来源。B 私密后不显示 B，C 仍可进入。 |
| `testCommunityMergeReusesLostCreateAndCommitAcrossAccountSwitch` | 丢弃第一次成功创建的响应，在原页重试，出现一个任务。换到另一账号不能看到草稿或 A，返回原账号可继续。同一提交先 201 再 200，回执一致。 |

受控任务 `mjob_41e88b10cbc250f5bb3a69eb` 已在独立 PostgreSQL 核验一次提交、两个版本和两个来源，三个模型阶段各调用一次。重试的创建、提交分别比较请求字节摘要。先前的字典序列化会导致同一保存重试的字节有差异。现在创建、取消和提交共用有序 JSON 编码，编辑草稿原始文档仍沿用原有编码。

本地库转换服务端 ID 时必须保留关联类型，防止创作来源出现解除按钮。此处曾在真实 UI 复现并修复。手动关联继续使用原 `note_link_id` 解除。

`make check-concurrency` 检查 Swift 6、完整并发检查、三个配置和包测试。模拟器另跑上述四项、NetworkResponseExecutionTests 和 LocalNoteEditorPersistenceSessionTests。依赖专用同步夹具的六项 live 测试不计入本轮。未进行真机采样。
