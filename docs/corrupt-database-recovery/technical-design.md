# 损坏库恢复技术方案

| 项 | 内容 |
|---|---|
| 状态 | 已实现。启动检查、隔离、空库、关于页和主面板通知都已接入 |
| 对照 | `docs/technical-design.md` 第 10 节；`docs/剪切板助手 功能清单 v1.0.md` 的「损坏库恢复」 |
| 范围 | 启动时发现 `history.db` 损坏后隔离原文件、新建空库，并说明需要重新积累 |

进程被强制退出后的恢复继续靠 WAL，不在本次改动里。

## 1. 问题

`Storage/SQLiteDatabase.swift` 打开库时设置 `journal_mode=WAL` 和 `synchronous=FULL`。已提交的写入在下次打开时由 WAL 补完，历史和置顶仍在。

损坏是另一件事：`history.db` 不是合法数据库，或数据页已经坏了。接入本方案之前，`App/AppDelegate.swift` 在 `HistoryStore` 初始化失败时弹出「无法打开历史数据库」，损坏文件留在原地，下次启动再次失败。

历史表和片段表在同一个 `history.db`。图片、原始负载和导入暂存区在库外：

```text
~/Library/Application Support/ClipboardAssistant/
├── history.db
├── history.db-wal
├── history.db-shm
├── payloads/<条目 id>/
├── thumbs/<条目 id>.jpg
└── staging/
```

`Storage/HistoryTransfer.swift` 的 `recoverArchives()` 会删除当前库没有引用的 `payloads/`、`thumbs/` 和 `staging/`。只把数据库改名、把负载留在原目录，随后的回收会删掉这些文件。隔离必须把负载目录一起移走。

## 2. 不做的事

- 不从损坏文件读取历史或片段，也不生成可导入的备份。
- 不提供应用内「从隔离目录恢复」按钮。用户若要自行放回，只能整目录手动替换，那不在本方案里。
- 不把权限不足、磁盘满、目录无法创建，或 `user_version` 大于 4，当成损坏。
- 不改变查询中途失败的行为。`AppModel.reload()` 仍保留当前列表，并提示「历史加载失败，请重试」。
- 不把剪切板正文、负载路径或 sqlite 页内容写入日志、关于页或诊断 JSON。

`user_version` 大于 4 时，沿用 `Storage/HistoryStore.swift` 已有的拒绝逻辑：关闭连接，不改名，不新建库。

## 3. 启动顺序

检查放在 `HistoryStore` 初始化之前。实现在 `Storage/DatabaseRecovery.swift`，由 `AppDelegate.launch` 调用，并已登记进 Xcode 工程。

```text
AppDelegate.launch
├── 存在 corrupt/<时间>/incomplete
│   ├── history.db 已不在，且 notice.json 是合法通知
│   │   └── 删掉 incomplete，交给 HistoryStore 建空库
│   └── 否则抛出打开失败，沿用现有提示，不创建 HistoryStore
├── 没有 history.db
│   └── 交给 HistoryStore 建空库
└── 有 history.db
    ├── 短连接 quick_check(1)，然后关闭连接
    ├── ok：打开现有库
    └── 损坏：先写 incomplete → 移走库和负载 → 写 notice.json → 删掉 incomplete → HistoryStore 建空库
```

短连接只用于判定，用完即关闭，再移动文件。打开或检查返回 `SQLITE_CORRUPT` 或 `SQLITE_NOTADB`，或者 `quick_check(1)` 的结果不是 `ok`，才进入隔离。`SQLITE_BUSY`、`SQLITE_LOCKED`、磁盘和权限错误不是损坏：关闭连接，走现有打开失败提示，不改名。

判定顺序：

1. 能读到 `user_version` 且大于 4：按未来版本拒绝，不隔离。
2. 打开、读版本或 `quick_check` 得到 `SQLITE_CORRUPT` / `SQLITE_NOTADB`，或检查结果不是 `ok`：隔离。
3. 其他错误：不隔离。

文件不存在且没有 `incomplete` 标记时，视为首次启动，或上次隔离已经完成但空库还没建出来。交给现有 `HistoryStore(directory:)` 创建空库。

## 4. 隔离

在应用支持目录下建立：

```text
corrupt/<yyyyMMdd-HHmmss>/
├── history.db
├── history.db-wal          （存在才移动）
├── history.db-shm          （存在才移动）
├── payloads/
├── thumbs/
└── staging/
```

先移动 `history.db-wal`、`history.db-shm`、`payloads/`、`thumbs/`、`staging/`，最后移动 `history.db`。不存在的文件跳过。

检查连接在移动文件前关闭。只读打开会把截断或缺少 WAL 的库当成暂时不可用，因此用可读写连接完成判定。创建隔离目录后、移动任何文件之前，先写入空文件 `incomplete`。写不出这个标记就不移动。任一步移动失败时，按相反顺序把已经移走的项移回原处。移回成功则删掉这次隔离目录。移回失败，或文件已经移走但 `notice.json` 写失败，或通知写完后删不掉 `incomplete` 时，留下标记并抛出打开失败。不删除已经移走的文件，不在原位创建新的 `history.db`。

下次启动只要发现任意 `corrupt/<时间>/incomplete`，就不再检查、不建库，仍弹出「无法打开历史数据库」。避免把移到一半的目录看成首次启动。唯一例外：原位已经没有 `history.db`，并且 `corrupt/notice.json` 是可读的合法通知，目录名非空且不含 `/` 或 `..`。这表示上次隔离已经完成，进程停在删掉标记之前。此时删掉 `incomplete` 后继续建空库。通知是目录、读不出、JSON 不合法，或原位数据库还在时，仍视为未完成。

全部移动成功后写 `corrupt/notice.json`，再让 `HistoryStore` 在原目录创建空库。现有迁移会把新库建到版本 4。新库上的 `recoverArchives()` 只看到空的负载目录。`corrupt/` 不参与回收，应用之后也不再打开里面的数据库。

多次损坏各自占用一个时间目录，应用不自动删除旧目录。`notice.json` 只记录最近一次。

片段只存在于 `history.db`，随库一起隔离，不单独抽出。

## 5. 界面与诊断

隔离成功后正常进入菜单栏，不弹「无法打开历史数据库」。

`corrupt/notice.json` 只含重置时间和隔离目录名，不含正文或绝对路径：

```json
{
  "resetAt": "2026-12-14T05:55:00+08:00",
  "folder": "20261214-055500"
}
```

`notice.json` 存在时，关于页和主面板横幅显示同一句：

```swift
L10n.text(
    "历史数据库已损坏，原文件已保留。历史和片段需要重新积累。",
    "The history database was damaged and the old files were kept. History and snippets need to be collected again."
)
```

主面板在 `HistoryPanelView` 单独显示这句，不放进 `AppModel.banner`。打开面板会清掉 banner，不能拿它当这次重置的通知。关于页加在 `Features/Settings/SettingsView.swift` 的关于区块。两处都提供「知道了」。确认后只删除 `notice.json`，隔离目录保留。删除失败时提示留在界面上。没有 `notice.json` 时不显示这句。

`AppModel.diagnosticsJSON()` 在 `notice.json` 存在时增加 `"databaseReset": true`，否则为 `false`。不增加目录名、路径或条数以外的内容。现有字段保持不变。

日志只记 sqlite 结果码和「已隔离」。不记 `quick_check` 的页详情，不记 `plain_text`。

## 6. 测试

实现时用临时目录，不打开用户真实的应用支持目录。建议放在 `Tests/`，并登记到 `ClipboardAssistantTests`。

- 合法库：`quick_check` 通过，文件留在原地，不产生 `corrupt/`。
- 截断文件或非数据库字节：原文件进入 `corrupt/<时间>/`，原位出现可查询的空库，`notice.json` 存在。
- 表定义被改坏、`quick_check` 在准备阶段失败：按损坏隔离，不把准备错误的原文写进日志。
- 带有条目 id 的 `payloads/` 随库移走。对新库执行 `recoverArchives()` 后，隔离目录里的负载仍在。
- 移动中途失败且移回成功：原文件回到原位，不创建第二份库，不写 `notice.json`，不留下 `incomplete`。
- 移动中途失败且移回也失败：留下 `incomplete`。再次准备同一目录时不建库。
- 隔离目录里已有 `incomplete`，原位没有 `history.db`，也没有合法通知：不建库。
- 隔离已经写好合法通知，只剩 `incomplete`：删掉标记，不移动隔离目录里的文件。
- 通知不可读、不是 JSON，或目录名含 `..` 时，即使原位没有数据库，仍因 `incomplete` 拒绝启动。
- 写不出 `incomplete`：原文件留在原地，不写通知。
- 通知写完但删不掉 `incomplete`：不在原位建库。标记后来能删掉时，下次准备只清标记。
- `user_version` 大于 4：不隔离，原文件不变。
- 诊断 JSON 在 `notice.json` 存在时包含 `databaseReset: true`，序列化结果不含剪切板正文。

## 7. 文档

功能清单中的「损坏库恢复」和 `docs/technical-design.md` 第 10 节已改为已落地，并指向本文。
