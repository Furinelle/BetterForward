# BetterForward（个人 fork）

这是 [SideCloudGroup/BetterForward](https://github.com/SideCloudGroup/BetterForward) 的个人 fork，部署在我自己的服务器上，作为个人账号的 Telegram 双向私聊机器人：别人私聊机器人的消息会转发到管理群里，一个用户对应一个话题，在话题里回复就能回给对方。

上游的功能介绍和部署方法见 [docs/README.md](../docs/README.md)（[English](../docs/README_en.md)）。这个 fork 只在上游之上加了下面几项，并且每天跟随上游更新。

## 和上游的区别

### 每天自动同步上游、测试、部署和回滚

服务器上的同步脚本每天运行一次：

1. 合并上游 `main`。翻译文件按 [`.gitattributes`](../.gitattributes) 处理：`.po` 用 union 合并，`.mo` 保留本地版本，合并后再从 `.po` 重新生成，避免每次同步都在二进制文件上冲突。
2. 运行 `pytest`，通过后推送到本仓库。
3. 如果线上容器的镜像标签不是当前提交，就构建新镜像并部署。服务器上同一个 compose 项目里跑着两个机器人，两个服务共用一行 `image:`，所以总是一起升级。部署前先停容器、备份两个数据目录；启动后逐个检查容器在运行、没有重启，并且日志里出现消息队列初始化完成，再观察 10 秒。
4. 健康检查不通过时，两个容器一起回到旧镜像重新启动，并发 Telegram 告警。只有新版本带了数据库迁移时才从备份恢复数据目录，否则保留数据，健康的那个机器人在检查期间处理的消息不会丢。上次失败的部署会在第二天自动重试，手动推送到 `main` 的提交也会自动上线。
5. 备份失败时用旧镜像把机器人拉起来再告警；其他任何意外退出也会告警。如果上次部署中途被打断、留下了备份，下次运行会先告警并停下，等人工处理。

脚本和 systemd 定时器在 [`deploy/sync/`](../deploy/sync)：[`sync-upstream.sh`](../deploy/sync/sync-upstream.sh) 由 `betterforward-sync.timer` 每天 UTC 20:00 触发（随机延迟 30 分钟以内）。仓库里的版本和服务器上运行的一致，只有三处不同：通知对象改为从环境变量 `NOTIFY_CHAT` 读取；机器人容器和数据目录的名单改为从环境变量 `CONTAINERS`、`DATA_DIRS` 读取，默认只有一个机器人；垃圾消息规则的更新脚本只放在服务器上，仓库版找不到它时跳过这一步。

### 功能改动

- **正则分类的垃圾消息检测**（[`regex_detector.py`](../src/utils/spam_detectors/regex_detector.py)）：按命名的正则分类匹配文字和图片说明，规则文件改动后自动重新加载，文件不存在时不启用。
- **自托管验证服务**（[`verify-worker/`](../verify-worker)）：用 Cloudflare Workers、Turnstile 和 SQLite Durable Object 实现了与 TGuard 兼容的验证接口，现有的 `tguard` 验证方式不改代码就能直接使用。Durable Object 是强一致的，机器人从别的地区查询也能马上看到验证结果。
- **验证流程**：用户发 `/start` 时直接发出验证，不再发默认欢迎语；后台轮询验证状态，通过后立刻通知；验证链接 5 分钟过期，超时会告诉用户。
- **用户信息**：管理群里查看用户信息时，显示用户所在的 Telegram 数据中心和估算的注册月份。

每项改动都带测试，和上游的测试一起在 CI 里运行。
