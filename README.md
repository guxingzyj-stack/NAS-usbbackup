# fnOS USB 自动备份

插上 U 盘 / 读卡器 / SD 卡 / 相机，自动把照片视频送进相册，其它文件单独归档。

**后台版本 v7.2.6 · 监控应用 v0.4.0** ｜ **设备 ZYJFN (192.168.0.31) / fnOS 1.2.1102 / ARM64**

绿联 UGOS Pro 的原生安装包、USB 读卡器自动备份及手机监控，见 [绿联版部署说明](ugos/README.md)。

---

## 快速了解

```
插卡 → 65规则极速锁只读 → 三级锁排队 → dry-run增量空间预检 → .rsync-partial隔离续传 → 写回执/Webhook通知
```

- **块设备层极速只读保护**：`65-usb-autobackup-ro.rules` 仅匹配 `SUBSYSTEMS=="usb"`，配合 `usb-set-ro.sh` 的 eMMC 硬保护与 `/vol[1-9]` 存储池精准排除，毫秒级锁定只读，既绝不误锁系统盘，又彻底杜绝任何写入导致 exFAT 损坏
- **兼顾整盘与分区设备**：`90-usb-autobackup.rules` 与 `usb-scan-all.sh` 同时支持传统分区卡（`sdb1`）和无分区表整盘 exFAT 卡（`sdb`）
- **三级并发与硬件生命周期绑定**：`设备锁 + UUID 锁 + 全局 USB 传输串行锁` 配合 `systemd` `BindsTo=dev-%i.device`，即使读卡器闪断变名（`sdb1`→`sdc1`）也绝不双进程并发踩踏，拔卡即刻回收旧进程
- **增量空间预检与半成品隔离**：传输前先 `rsync --dry-run` 精确测算新增字节并预留 `2GB` 安全水位；未传完视频隐藏在 `.rsync-partial`，绝不向相册暴露损坏缩略图
- **安全与高性能内联同步**：采用 `--safe-links` 防软链接越权，内联 `--chown/--chmod` 取代全盘递归 `chown -R`；无变更定时扫描 0.1s 静默短路，不闪烁回执、不唤醒硬盘
- **全流程可观测**：进行中实时刷新 `_BACKUP_RUNNING.txt`，成功写 `_BACKUP_DONE.txt`，失败/中断写 `_BACKUP_FAILED.txt`，并支持可选 Webhook 推送

---

## 目录结构

```
usb-auto-backup/
├── README.md                              # 本说明文档
├── MAINTAIN.md                            # 完整维护手册与故障复盘
├── CHANGELOG.md                           # 版本演进记录
├── LICENSE                                # MIT 开源许可证
├── .gitignore
├── nas/                                   # NAS 生产环境代码（唯一真源）
│   ├── install.sh                         # 一体化安装 / 升级 / 卸载 / 自检脚本
│   ├── bin/
│   │   ├── usb-backup.sh                  # 核心备份脚本 -> /usr/local/sbin/
│   │   ├── usb-scan-all.sh                # 定时全盘扫描脚本 -> /usr/local/sbin/
│   │   ├── usb-camera-import.sh           # 相机 PTP/MTP 抓取脚本 -> /usr/local/sbin/
│   │   ├── usb-diag.sh                    # 一键诊断脚本 -> /usr/local/sbin/
│   │   └── usb-set-ro.sh                  # udev 极速前置只读锁定脚本 -> /usr/local/sbin/
│   ├── config/
│   │   └── usb-autobackup.conf.example    # 外置配置模板 -> /etc/usb-autobackup.conf
│   ├── systemd/
│   │   ├── usb-autobackup@.service        # 块设备备份服务模板（BindsTo 硬件生命周期）
│   │   ├── usb-camera-import.service      # 相机导入服务
│   │   ├── usb-scan-all.service           # 定时扫描服务
│   │   └── usb-scan-all.timer             # 2 分钟定时器
│   ├── udev/
│   │   ├── 65-usb-autobackup-ro.rules     # 前置块设备只读锁定规则
│   │   └── 90-usb-autobackup.rules        # 4 条服务触发规则（USB 整盘 / USB 分区 / mmcblk / 相机）
│   ├── logrotate/
│   │   └── usb-autobackup                 # 日志轮转配置（5MB×3）
│   └── tools/
│       ├── bootstrap-ssh.sh               # 一次性写入 SSH 公钥与最小权限 sudoers
│       └── scan-deploy.sh                 # 参数化容器拉取部署脚本
├── packaging/deb/                         # Debian 安装包钩子（postinst/prerm/postrm）
├── monitor/fpk/                            # 飞牛应用中心 ARM64 监控应用
├── scripts/
│   ├── build-deb.py                       # 纯 Python 跨平台打包 .deb（输出至 dist/）
│   ├── build-fpk.py                       # 调用官方 fnpack 打包监控应用
│   └── deploy-deb.ps1                     # 一键打包 + SSH 推送 + dpkg 安装脚本
├── tests/
│   ├── test-backup-logic.sh               # 核心备份逻辑回归
│   └── test-monitor.py                    # Linux 上使用 rsync 验证进度和监控接口
└── archive/                               # 历史归档（仅供追溯，勿直接安装）
    ├── history/                           # v1~v6.3 历史脚本与热修补记录
    └── windows/                           # 早期 Windows PowerShell 备用方案
```

---

## 安装与升级

### 在飞牛 App 查看备份

1. 等当前备份任务结束，先升级后台到 v7.2.6。后台会创建监控状态和备份设置的专用权限。
2. 在飞牛桌面打开「应用中心 → 手动安装」，选择 `dist/usbbackupmonitor_0.4.0_arm64.fpk`。已装早期版本时，此步骤会升级应用。
3. 用 NAS 管理员账号在手机飞牛 App 打开「USB 备份监控」。插卡后查看当前任务的阶段和进度，展开最近备份查看失败原因、相机去重统计或拔卡提示。

### 选择备份目标

打开「备份目标」，选择已挂载的存储空间，保存后下一次备份生效。首次使用默认自动选择。指定的卷未挂载时，任务等待该卷出现，超时后可在备份历史查看失败原因。选中的卷同时用于 USB 文档归档、USB 媒体和相机导入。每个卷使用自己的归档目录和增量记录，切换目标后可能需要重新备份卡上的文件。若照片要显示在飞牛相册中，应将所选卷内的相册目标目录加入相册库。

### 开关自动备份

监控页顶部的「自动备份」开关默认开启，修改后立即生效，重启后保留。关闭时暂停 USB、SD 卡和相机的自动触发，已开始的任务继续运行。重新开启后，已插入的 USB 或 SD 卡会在下一轮定时扫描中检测，已插入的 PTP/MTP 相机需重插。

Windows 可用 `python scripts/build-fpk.py --unsigned` 调用 NAS 上的官方 `fnpack`，构建供本机测试的安装包。正式签名构建在打包机配置飞牛开发者证书后省略 `--unsigned`。监控应用通过 fnOS 统一网关和本地 Unix Socket 服务，卸载监控应用后，后台仍能继续备份。历史位于 `/var/lib/usb-autobackup/status`。

### 方式一：D + B 一键 `.deb` 打包 + SSH 部署（最推荐）

Windows 电脑上直接打包并用 `dpkg` 原子安装（自动保留 `/etc/usb-autobackup.conf`、自动重载 systemd 与 udev、支持 `apt remove/purge` 与版本查询）：

```powershell
# 正式版本部署
.\scripts\deploy-deb.ps1

# 开发调试自动带时间戳版本号（如 7.0.0+20261130.233000）
.\scripts\deploy-deb.ps1 -Dev
```

也可单独构建 `.deb` 分享给其他 fnOS（ARM64/x86 通用 `Architecture: all`）：

```powershell
python scripts/build-deb.py --version 7.2.6
# 在目标 NAS 上执行：
# sudo dpkg -i --force-confdef --force-confold ./fnos-usb-autobackup_7.2.6_all.deb
```

### 方式二：手动运行安装脚本（通用备选）

直接把项目同步到 NAS 后执行一键安装（已有的 `/etc/usb-autobackup.conf` 会自动保留，且会自动备份旧版 `usb-backup.sh`）：

```bash
sudo bash nas/install.sh install
```

常用运维命令：

```bash
# 自检脚本语法、规则、依赖与定时器状态
sudo bash nas/install.sh check

# 查看已安装 deb 包状态 / 卸载
dpkg -s fnos-usb-autobackup
sudo apt-get remove fnos-usb-autobackup
```

### 方式三：无 SSH 密码时的临时容器通道（仅过渡用）

若尚未配置 SSH，可在电脑端项目根目录起静态服务：

```powershell
python -m http.server 8091 --bind 0.0.0.0 --directory <项目根目录>
```

通过特权容器 `nsenter` 进入宿主机后，传入你的电脑 IP 执行：

```sh
nsenter -t 1 -m -u -i -n -p -- bash -c 'SRV="http://<你的电脑IP>:8091" bash <(curl -fsSL "$SRV/nas/tools/scan-deploy.sh")'
```

> **强烈建议趁此配置 SSH 公钥并关闭特权容器**：
> ```sh
> nsenter -t 1 -m -u -i -n -p -- bash -c 'TARGET_USER=zyj bash <(curl -fsSL "http://<你的电脑IP>:8091/nas/tools/bootstrap-ssh.sh") "<你的SSH公钥>"'
> ```
> 验证 `ssh zyj@192.168.0.31` 正常后，即可停用并删除特权 Docker 容器，以后直接用 `scp` + `ssh` 更新。

---

## 配置与常用命令

配置文件位于 `/etc/usb-autobackup.conf`（由 `nas/config/usb-autobackup.conf.example` 复制生成），可调整目标目录、`TARGET_UID`、`MIN_FREE_MB`、`VERIFY` 等参数，**修改后即时生效，无需重写脚本**。

```bash
# 查看定时器
systemctl list-timers usb-scan-all.timer

# 立刻手动跑一次备份
sudo /usr/local/sbin/usb-backup.sh sdb1

# 运行诊断（输出到终端；加 -o /tmp/diag.txt 可保存文件）
sudo /usr/local/sbin/usb-diag.sh

# 查看日志
tail -50 /var/log/usb-backup.log

# 语法检查与自检
sudo bash nas/install.sh check
```

---

## NAS 目录结构

```
/vol1/1000/
├── Photos/                      ← 相册库根
│   └── U盘导入/                  ← 媒体备份（按卡 UUID 分子目录）
│       └── <卡名>/
│           ├── .usb-autobackup-id   ← UUID 标记，勿删
│           ├── _BACKUP_DONE.txt     ← 仅全部成功时生成
│           └── _BACKUP_FAILED.txt   ← 若出现，严禁格式化/删除源卡！
└── U盘备份/                      ← 非媒体文件归档
    └── <卡名>/
```

---

## 出问题时

先看 [MAINTAIN.md](MAINTAIN.md) 第六节「故障排查」表格，或执行 `sudo /usr/local/sbin/usb-diag.sh`：

1. **读卡器灯亮吗** —— 不亮是物理连接问题
2. **看目标目录回执**：
   - 存在 `_BACKUP_DONE.txt` → 确认里面的“拔卡提示”是否需要先在 fnOS 点「安全弹出」
   - 存在 `_BACKUP_FAILED.txt` → **严禁拔卡或删卡**，按提示排查 `/var/log/usb-backup.log`
3. **`/var/log/usb-backup.log` 最后几行** —— 有没有 `!!` 开头的警告
