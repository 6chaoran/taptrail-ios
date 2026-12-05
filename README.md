# 滴账 · TapTrail

滴账通过 iPhone 的 Apple Pay 交易自动化记录日期时间、卡片别名、商户、金额和地点。账本支持手动补录、按币种查看本月已入账金额、处理暂未结算的交通交易，以及导出 CSV。

## 在云端构建 IPA

在 GitHub 仓库的 **Actions → Build iPhone IPA** 里点击 **Run workflow**。macOS runner 会检查账本、用 Xcode 构建 App，并把未签名的 IPA 放到该次运行的 **Artifacts → TapTrail-IPA**。下载 ZIP 后，用 iPhone 的「文件」App 解压即可看到 `TapTrail.ipa`。安装时仍使用你现有的侧载签名流程。工作流无需在 GitHub 保存 Apple 账号或签名密钥。

需要给侧载工具提供 URL 时，在运行工作流时勾选 **Publish a direct IPA link as a GitHub prerelease**。完成后可从运行摘要复制 `app.taptrail.ledger.ipa` 的直链。发布文件用 IPA 的 Bundle ID 命名，使 SideStore 能在从 URL 安装时核对包内标识。

## 在 Mac 上构建 IPA

本地构建需要一台装有 Xcode 26 或更新版本的 Mac。App 的部署目标是 iOS 17，使用 SwiftUI、App Intents 和系统 SQLite。

```bash
./Tools/build-ipa.sh
```

脚本生成 `dist/TapTrail.ipa`，交给你现有的侧载工具签名和安装。也可以用 Xcode 打开 `TapTrail.xcodeproj`，在 Signing & Capabilities 选择自己的团队，然后连接 iPhone 直接运行。升级时请用同一个签名团队和 Bundle ID 覆盖安装。如果要改用其他签名或重新安装，先备份现有账本。

## 接入现有的快捷指令

1. 在 iPhone 打开一次滴账。进入「设置」检查默认币种，当前初始值为 SGD。
2. 在「快捷指令」打开已有的 Wallet 交易自动化，保留交易触发卡片和「立即运行」设定。加入滴账的「记录 Apple Pay 消费」，把现有变量接到这个动作。
3. 将日期和时间接到「交易日期时间」，卡片别名接到「卡片名称」，商户接到「商户名称」，数值接到「金额」。没有日期时会使用动作收到时的时间。地点接现有的地址或坐标文字，保留你已采集到的粒度。
4. 快捷指令能取得币种时，传 ISO 代码，例如 SGD、USD 或 JPY。传空值会使用设置里的默认币种。空金额可以留空，已取得的零元也可以传入。
5. 当你能确认这笔是交通交易时，可把「这是交通交易」设为真。商户包含 MRT、SimplyGo 或 TransitLink 时，滴账也会识别为交通交易。
6. 「记录 ID」可以留空。若你的快捷指令会重试同一次保存，可在首次执行时生成 UUID，并在重试时传同一个值。滴账在本地保存成功后返回这笔交易的 ID。
7. 完成一笔实际交易后，在滴账「设置 → 快捷指令」核对动作收到和保存时间，再到交易列表确认字段。验证成功后可以停用追加到 Notes 的步骤。

## 交通和重复记录

- 交通交易的金额为空或为零时进入「交通待结算」。空值和零会分别保留。
- 账单显示实际车费后，打开待处理记录填入实际金额。如果实际金额确实为零，在编辑页确认零元即可。月度合计只包含已记账的交易。
- 同一 UUID 的写入重试只保留一笔。90 秒内卡片、商户、币种和金额都相同的普通自动记录会提示「疑似重复」，交由你确认。标为重复的记录仍可查看，并从合计移除。

## iCloud Drive 备份与换机恢复

1. 在「设置 → iCloud Drive」选择一个 iCloud Drive 文件夹。也可以在「文件」App 预先建立 `TapTrail` 文件夹。
2. 打开滴账时，App 会检查变化并把独立的 SQLite 快照写到该文件夹。你也可以点「立即备份」。写入成功后，在「文件」里可看到 `TapTrail-<安装ID>.sqlite`。更换设备前，确认这个文件已经同步到 iCloud Drive。
3. 在新 iPhone 安装滴账，进入「设置 → 从 SQLite 备份恢复」，选择旧设备的快照。恢复会补入缺少的记录，保留新设备已有的记录。随后重新选择备份文件夹，启用新设备的自动备份。

App 将写入中的数据库放在设备本地。iCloud Drive 保存每次安装各自的最新快照，用于换机恢复。自动备份在打开 App 时运行，长期只通过快捷指令记账时，记得打开一次滴账以备份最新记录。文件访问由你在 iOS「文件」中授权，使用现有 iCloud Drive，无需为 App 配置独立的 iCloud 容器。

## 验证

```bash
./Tools/check-ledger.sh
```

核心检查可在有 Swift 和 SQLite 的环境中运行。真机验收时，检查当前 iOS 能在自动化里看到「记录 Apple Pay 消费」，再测一笔 App 处于后台的交易、一笔空金额的交通交易，以及从 iCloud Drive 恢复到另一台设备或空账本。GitHub Actions 会在 macOS 上编译 App。快捷指令触发和 iCloud Drive 恢复仍需在 iPhone 上验收。
