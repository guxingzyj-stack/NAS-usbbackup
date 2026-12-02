# Changelog

## [7.2.6] - 2026-12-01

- ARM64 监控应用 v0.4.0 新增自动备份开关。关闭时暂停接收新的 USB、SD 卡及相机自动任务，已开始的任务继续执行。设置在 NAS 上持久保存。

## [7.2.5] - 2026-12-01

- ARM64 监控应用 v0.3.0 支持选择已挂载的 NAS 存储空间，USB 和相机导入共用该设置。
- 指定存储空间未挂载时暂停等待并报告原因。任务状态记录本次使用的存储空间。

## [7.2.4] - 2026-12-01

- 相机 PTP/MTP 导入保留相机目录结构，并按 SHA-256 与历史相机批次比对。内容相同的文件跳过，同名且内容不同的文件分别保留。相机文件仍须先下载校验，下载失败的批次不会发布到相册。
- 提供 ARM64 飞牛监控应用，支持手机查看 USB 进度、相机导入阶段、近期结果与拔卡提示。
- 扫描或空间预检出错时停止备份并写失败结果。只有已挂载的 NAS 数据卷可作为自动备份目标。

## [7.2.3] - 2026-12-01

### Fixed
- **eMMC 与系统盘开机早期硬保护**：`65-usb-autobackup-ro.rules` 移除 `mmcblk` 触发，`usb-set-ro.sh` 入口直接硬拦截 `mmcblk0/1/2` 及 `*boot*`/`*rootfs*`，防止开机早期 `/proc/mounts` 未就绪时误锁根分区；同时精准恢复 `/vol[1-9]` 存储池排除，不误伤 `/vol00` 外接卡。
- **支持无分区表整盘设备**：`90-usb-autobackup.rules` 与 `usb-scan-all.sh` 新增整盘 `sd[a-z]` 规则，兼容直接格式化为 exFAT 的无分区表 U 盘/存储卡。

## [7.2.2] - 2026-12-01

### Fixed
- **`parse_rsync_stat` 科学计数法双重加固**：`awk` 使用 `printf "%s"` 绕开 `mawk` 默认 `%.6g` 输出，外加 Bash 纯数字二次过滤，彻底杜绝超 10GB 增量预检算术报错。
- **修复 `/vol00` 误排除**：移除 `usb-set-ro.sh` 对 `/vol[0-9]*` 的宽泛匹配，确保插入后 `udev` 前置 `blockdev --setro` 第一时间生效。

### Changed
- `RSYNC_BWLIMIT` 默认调整为 `"45M"`，`RSYNC_TIMEOUT` 调整为 `120`（并由 `postinst` 自动迁移旧配置值），兼顾 USB 3.0 带宽与偶发总线抖动容忍度。

## [7.2.1] - 2026-12-01
- 初版修复 `parse_rsync_stat` 在 `mawk` 下输出科学计数法的问题并补充超 10GB 测试用例。

## [7.2.0] - 2026-12-01

### Added
- **三级并发控制**：`lock-dev-$KNAME` + `lock-uuid-$UUID` + `global-transfer.lock`，配合 `systemd` `BindsTo=dev-%i.device` 与 `KillMode=control-group`，彻底解决 USB 闪断重命名（如 `sdb1` → `sdc1`）时的双进程踩踏与僵尸 `rsync` 残留。
- **增量空间预检（Pre-flight Check）**：正式拷贝前通过 `rsync --dry-run --stats --no-human-readable` 毫秒级计算实际新增字节数，要求目标卷剩余空间 `>= 待传增量 + MIN_FREE_MB(默认 2048MB)`，防止大卡写爆 NAS 存储池。
- **半成品文件隐藏隔离**：改用 `--partial-dir=.rsync-partial` 并在扫描和统计时排除，未传完视频绝不直接暴露给 fnOS 相册索引，重插自动断点续传。
- **实时状态与通知**：同步期间生成 `_BACKUP_RUNNING.txt` 展示阶段与待传规模；中途拔卡中断自动由 `trap` 转为 `_BACKUP_FAILED.txt`；新增可选 `NOTIFY_WEBHOOK_URL`（兼容飞书/企微/钉钉文本机器人）。
- **前置 `65-usb-autobackup-ro.rules` 与多盘位安全识别**：通过 `SUBSYSTEMS=="usb"` 与纯内核态 `/proc/mounts` 极速检查，既抢在用户态挂载前锁定只读，又确保多盘位 SATA NAS 内部硬盘（`sdb`/`sdc`）不受影响，且兼容纯 eMMC 机型的 `sda1` 外接盘。
- **定时扫描静默短路**：`UMOUNT_AFTER=0` 模式下，当 `_BACKUP_DONE.txt` 已存在且 `--dry-run` 增量为 0 时直接静默退出，不闪烁回执、不刷日志、不唤醒休眠硬盘。
- **自动化回归测试与交付闭环**：新增 `tests/test-backup-logic.sh`、`LICENSE`（MIT）、`CHANGELOG.md`，补全 `.deb` `postrm purge` 彻底清理以及 `systemd` 安全沙箱（`PrivateTmp=yes`、`ProtectKernel*`）。

### Changed
- 用 `rsync --safe-links --chown --chmod` 内联完成权限设置与软链接逃逸防护，移除事后 `O(N)` 全盘递归 `chown -R` / `chmod -R`。
- 新增 `RSYNC_TIMEOUT=30`，防止读卡器卡死后进程无限挂起。

## [7.1.0] - 2026-12-01
- 新增 `usb-set-ro.sh` 块设备层 `blockdev --setro` 只读锁定、`RSYNC_BWLIMIT="20M"` 限速、`FOUND.[0-9][0-9][0-9]` 过滤及定时扫描 `LOCK_WAIT=0`。

## [7.0.0] - 2026-11-30
- 重构项目结构，新增跨平台纯 Python `.deb` 打包器与 `deploy-deb.ps1` 一键 SSH 部署、诚实成功/失败回执、垃圾目录 `find -prune` 及外置 `/etc/usb-autobackup.conf`。
