# fnOS USB 自动备份 — 维护手册

> 最后更新：2026-12-01 10:45
> 后台版本 **v7.2.6**（`nas/bin/usb-backup.sh` → `/usr/local/sbin/usb-backup.sh`）
> 设备：ZYJFN / fnOS 1.2.1102 / Rockchip RK3568 / ARM64

---

## 一、它做什么

插上 U 盘、读卡器、SD/TF 卡，自动分流备份到 NAS：

```
插卡
  ↓
udev 触发（或定时器每 2 分钟扫描）
  ↓
源卡以只读方式挂载
  ↓
┌─────────────────────────────────────────┐
│ 图片 / 视频  → /vol1/1000/Photos/U盘导入/<卡>/  │  相册可见
│ 其它文件     → /vol1/1000/U盘备份/<卡>/        │  仅文件管理器
└─────────────────────────────────────────┘
  ↓
写 _BACKUP_DONE.txt
  ↓
sync + 卸载
```

**核心原则：源卡全程只读，一个字节都不写。**

---

## 二、当前部署状态

| 项目 | 位置 | 状态 |
|---|---|---|
| 备份脚本 | `/usr/local/sbin/usb-backup.sh` | **v7.2.6** (`nas/bin/usb-backup.sh`) |
| 块设备只读钩子 | `/usr/local/sbin/usb-set-ro.sh` | `65` 规则极速前置 `blockdev --setro`（含 eMMC 硬保护） |
| 定时扫描脚本 | `/usr/local/sbin/usb-scan-all.sh` | 已纳入仓库 (`nas/bin/usb-scan-all.sh`) |
| 相机导入脚本 | `/usr/local/sbin/usb-camera-import.sh` | gphoto2，已纳入仓库 (`nas/bin/usb-camera-import.sh`) |
| 诊断工具 | `/usr/local/sbin/usb-diag.sh` | 已纳入仓库 (`nas/bin/usb-diag.sh`) |
| 外置配置文件 | `/etc/usb-autobackup.conf` | 可调参数分离，升级不覆盖 |
| udev 规则 | `/etc/udev/rules.d/{65,90}-usb-autobackup*.rules` | `65` USB 只读锁 + `90` 4 条触发规则（整盘 / 分区 / mmcblk / 相机） |
| 服务单元 | `/etc/systemd/system/usb-autobackup@.service` 等 | 含模板、相机、定时扫描服务 |
| 定时器 | `/etc/systemd/system/usb-scan-all.timer` | **每 2 分钟** |
| 日志与轮转 | `/var/log/usb-backup.log` + `/etc/logrotate.d/usb-autobackup` | 单文件上限 5MB，保留 3 份压缩归档 |
| 任务状态 | `/var/lib/usb-autobackup/status` | 后台按任务原子写入 JSON，`usbbackupstatus` 组只读 |
| 备份目标 | `/var/lib/usb-autobackup/target/volume` | 由监控应用保存，USB 和相机任务开始时读取 |
| 自动备份开关 | `/var/lib/usb-autobackup/target/automatic-paused` | 标记存在时暂停自动触发，已开始的任务继续 |
| 监控应用 | `monitor/fpk` | ARM64 FPK，供飞牛 App 和网页调整自动备份、选择存储空间并查看进度 |

**持久化验证**：udev 规则、服务、定时器均写入 `/etc/`，重启后自动恢复。
`systemctl enable` 已创建 `timers.target.wants` 软链接。

**离线运行**：全部组件在本地，不依赖网络。系统时间可能因无 NTP 而重置，
但不影响备份正确性（rsync 比对的是文件自身 mtime，不是系统时间）。

---

## 三、触发的两条路径

| 路径 | 触发条件 | 延迟 | 是否自动卸载 |
|---|---|---|---|
| **udev** | 设备插入瞬间（`ACTION=="add"`） | 立即 | 是 |
| **定时器** | 每 2 分钟扫描已挂载设备 | ≤2 分钟 | 否（保持挂载） |

**为什么需要定时器**：udev 只在插入时发一次事件。卡插着不动、通过 SMB
往里拷文件，不会再触发。定时器弥补这个盲区。

**定时器脚本**调用 `usb-backup.sh` 时传 `UMOUNT_AFTER=0`，避免打断 SMB 访问。

---

## 四、版本历史

| 版本 | 改动 | 解决什么问题 |
|---|---|---|
| v1–v4 | 基础备份、媒体分流 | — |
| **v5** | UUID 复用、系统盘排除、权限修正 | 同卡重复建目录；误备份 eMMC |
| **v6** | 只读加固 | **exFAT 引导区被写坏** |
| **v6.1** | `remount,ro` 优先于 `umount` | umount 失败导致放弃备份 |
| **v6.2** | `find -iname` + `--files-from` | **视频漏备份（大小写/中文名）** |
| **v6.3** | 移除 remount，加 `--partial` | **大文件中途中断、外接存储反复弹出** |
| **v7.0** | 诚实回执、垃圾剪枝、外置配置、全组件入库 | **失败误报完成、垃圾目录漏过、仓库缺件与旧版陷阱** |
| **v7.1** | `udev` 前置 `blockdev --setro`、限速 `20M`、`LOCK_WAIT=0` | **fnOS 读写挂载复发 exFAT 损坏、高负载掉盘与定时锁阻塞** |
| **v7.2** | 三级锁 + `BindsTo`、`--dry-run` 预检、`.rsync-partial`、内联权限、`65` 规则 | **USB 闪断变名双进程踩踏、半成品污染相册、大卡写爆空间、递归 `chown` 放大** |
| **v7.2.2** | `parse_rsync_stat` 双重加固、去掉 `/vol*` 误排除、限速 `45M`、超时 `120` | **空间预检算术报错、udev 只读锁被静默跳过、偶发 USB 抖动即判整批失败** |
| **v7.2.3** | eMMC 硬保护、`/vol[1-9]` 精准排除、新增整盘 `sd[a-z]` 规则 | **开机早期误锁系统盘 `mmcblk1`、无分区表整盘卡不触发备份** |

### v6：只读加固（2026-11-30 20:41）

**事故**：用户 TF 卡插回电脑后提示"需要格式化"。

**根因**（两个缺陷叠加）：

```bash
# 缺陷 1：只读挂载失败时回退到读写
if [ "$ok" = "0" ]; then
    mount "$DEV" "$MP"        # 没有 -o ro！这是读写挂载
fi

# 缺陷 2：复用 fnOS 的挂载点但不卸载
if [ -n "${EXIST_MP:-}" ]; then
    MP="$EXIST_MP"; WE_MOUNTED=0    # fnOS 挂的是 rw，备份完不 umount
fi
```

读写挂载 + 未干净卸载 → exFAT 引导区更新写一半 → Windows 认不出。

**修复**：三道防线

1. 只读失败 → **直接放弃**，绝不回退读写
2. 系统挂载点是 rw → `remount,ro` 转换
3. 挂载后 `findmnt` 校验，不是 `ro` 就退出

**数据恢复**（重要经验）：

```cmd
chkdsk E:          # 先只读扫描，确认数据还在
chkdsk E: /f       # 再修复
```

实际结果：961 个文件 / 53.34 GB **零损失**，`0 KB in bad sectors`。
exFAT 的主引导区损坏可用备份引导记录恢复，**数据完全不动**。

### v6.1：remount 替代 umount（20:49）

v6 发现 rw 挂载点会 `umount` 后重挂。但 fnOS 的相册索引进程可能占着卡，
`umount` 失败 → 脚本放弃 → 用户以为备份了实际没有。

**修复**：优先 `mount -o remount,ro`（不断开挂载点），失败才 umount。

### v6.2：解决视频漏备份（21:27 → 22:00）

**现象**：`10月22日.mp4`(254MB)、`202111132110.mp4` 两个视频始终不进相册。

**根因 1：扩展名大小写**

```bash
--include="*.mp4" --include="*.MP4"   # 只有全小写和全大写
--exclude='*'                         # .Mp4 / .MOV 全部漏掉
```

**根因 2：中文文件名**

rsync 运行时 locale 非 UTF-8 时，中文名可能转换失败。

**修复**：不再依赖 rsync 的 include 规则，改用 find 生成清单

```bash
export LANG=C.UTF-8
find "$MP" -type f \( -iname '*.mp4' -o -iname '*.mov' ... \) -printf '%P\0' > /tmp/ml.txt
rsync -rltD --from0 --files-from=/tmp/ml.txt "$MP/" "$MEDIA_TARGET/"
```

`-iname` 大小写不敏感，`--from0` 用 NUL 分隔支持任意文件名。

**本地验证**（`_test_find.sh` 已删除，逻辑记录在此）：

```
输入: a.Mp4 / b.MP4 / c.mp4 / 10月22日.mp4 / big_video.mov / readme.txt / x.THM
输出: 全部 5 个媒体文件 ✓   readme.txt / x.THM 正确归类到其它 ✓
旧逻辑: *.mp4 匹配 2 个, *.MP4 匹配 1 个, a.Mp4 匹配不到
```


### v6.3：停止与 fnOS 抢挂载（23:20）

**现象**：大文件（254 MB 视频）永远传不完；文件管理器里「外接存储」每 2 分钟
出现一次又消失；用户描述为"盘在反复插拔"。

**根因**：v6.1 引入的 `remount,ro` 与 fnOS 的挂载服务打架。

```
大文件开始传（10-30 秒）
   ↓
定时器每 2 分钟触发
   ↓
脚本 mount -o remount,ro 改挂载属性
   ↓
fnOS 监控到属性变化 → 判定设备异常 → 卸载卡
   ↓
rsync 报错退出，大文件传不完
   ↓
「外接存储」消失
   ↓
下轮扫描重新挂载，重复循环
```

**文件越大越容易中招** —— 小图片几秒传完碰不上，大视频必然撞上下一轮 remount。

**修复**：完全不碰 fnOS 的挂载属性。

```bash
# v6.2（错误做法）
mount -o remount,ro "$EXIST_MP"

# v6.3（正确做法）
MP="$EXIST_MP"        # 直接读，一个字都不改
WE_MOUNTED=0
```

**附带改进**：rsync 加 `--partial`，中断后下次接着传而不是从头开始。

**安全性说明**：备份全程只读，从不写卡。之前 exFAT 损坏的根因是
「只读挂载失败回退读写」+「未干净卸载」，这两个在 v6 已修复，
与是否 remount 无关。所以放弃 remount 不降低安全性。

**验证结果**：大文件一次传完，外接存储稳定显示，不再反复弹出。

### v7.0：数据安全加固、垃圾过滤修复与工程化整理

**解决的问题**：
1. **修复失败误写成功回执**：仅当 `RC1=0 && RC2=0` 时生成 `_BACKUP_DONE.txt`；只要有错误就删除完成标记并生成 `_BACKUP_FAILED.txt`（退出码 `1`），醒目警告切勿删卡/格式化。
2. **拔卡提示如实告知**：先执行 `sync` 与安全卸载，再根据是否自行卸载或复用 fnOS 读写挂载，在回执中明确提示“可直接拔卡”或“请先在 fnOS 文件管理器点击安全弹出”。
3. **修复 `find` 垃圾过滤失效**：v6.2/v6.3 切换 `--files-from` 后，原 `--exclude` 无法阻挡 `find` 扫出的 `$RECYCLE.BIN`、`System Volume Information`、`.Trashes`、`.DS_Store`、`._*`、`.THM`、`.LRV`。v7.0 改用 `find -prune` 整棵剪枝，并删除残留死代码。
4. **统计口径统一 & 防冲突加固**：图片/视频扩展名数组单一数据源，确保拷贝与统计一致；`mktemp` + `trap` 清理临时清单；`pick_new` 递增编号避免目录冲突覆盖 `.usb-autobackup-id`。
5. **配置外置与全组件入库**：新增 `/etc/usb-autobackup.conf`、补齐 `usb-scan-all.sh` / `.timer` / `logrotate` / 3 条 `udev` 规则 / 一体化 `install.sh` 与 `tools/bootstrap-ssh.sh`，历史脚本统一归档至 `archive/`。

### v7.1：根治 fnOS 读写挂载复发 exFAT 损坏与高负载掉盘

**复发根因**：v6.3 起为避免 `remount,ro` 与 fnOS 冲突而直接复用 fnOS 的 `rw` 挂载点且不卸载，卡在读写状态下未安全弹出或因总线波动断连时，exFAT 引导区再次受损提示需要格式化。

**解决方式**：
1. **内核块设备层只读锁定**：在先于 fnOS `99-usb-notify.rules` 的 `90-usb-autobackup.rules` 中调用 `usb-set-ro.sh` 执行 `blockdev --setro`，物理禁止任何写入（同时不动 fnOS 挂载动作，不引发中途弹盘）。
2. **温和限速 + 碎片排除 + 非阻塞定时扫描**：默认 `RSYNC_BWLIMIT="20M"` 减轻 ARM USB 供电与发热掉盘；`PRUNE_DIRS` 排除 `FOUND.[0-9][0-9][0-9]`；定时扫描传 `LOCK_WAIT=0` 正忙即退；修复 `tr` 字符集顺序警告。

### v7.2：商用级可靠性与安全性全面加固

**解决的商用级问题**：
1. **彻底封堵 `sdb1` → `sdc1` 闪断重命名并发踩踏**：新增 `lock-uuid-$UUID` 与 `global-transfer.lock` 三级锁，并在 `usb-autobackup@.service` 绑定 `BindsTo=dev-%i.device` + `KillMode=control-group`，物理掉线即刻回收旧 `rsync` 进程并由 `trap` 写入中断告警。
2. **半成品隐藏隔离 + 增量空间预检**：改用 `--partial-dir=.rsync-partial` 隐藏未传完视频（不污染 fnOS 相册）；同步前通过 `rsync --dry-run --stats --no-human-readable` 精确计算新增待传体积，确保 `剩余空间 >= 待传增量 + 2GB 安全水位`。
3. **性能优化与安全收口**：用 `rsync --safe-links --chown --chmod` 消除软链接越权与事后 `O(N)` 全盘递归 `chown -R`；无增量定时扫描 0.1s 静默退出；前移 `65-usb-autobackup-ro.rules` 并加 `SUBSYSTEMS=="usb"` 保护多盘位 NAS 内部 SATA 硬盘；新增 `_BACKUP_RUNNING.txt`、Webhook 通知、`systemd` 沙箱、`postrm purge` 与 `tests/test-backup-logic.sh` 自动化测试套件。
---

### v7.2.2：实机排障暴露的三个缺陷（2026-12-01 01:12）

背景：一张 119 GB 的 exFAT 卡，**每次备份必爆 `Input/output error (5)`**，卡在 27 GB / 870 文件，
反复重试 20 分钟无进展。实机排查后定位到**一个硬件问题 + 两个代码缺陷**。

#### 缺陷 1（高）：`parse_rsync_stat` 可能输出科学计数法

**现象**（日志原文）：

```
usb-backup.sh: line 426: 3.73313e+10 + 1321536610 : syntax error: invalid arithmetic operator
usb-backup.sh: line 427: DELTA_BYTES: unbound variable
```

`DRY_M_BYTES` 本该是 `37331312640`，却变成了 `3.73313e+10`，导致 `$(( ))` 算术失败、
`DELTA_BYTES` 未定义、**空间预检静默失效**（脚本因为没开 `set -e` 继续往下跑）。

**根因**：`awk` 的 `print $2` 对"数字字符串"会按 `OFMT`（默认 `%.6g`）输出，大数字就被转成科学计数法。

**复现难点**：NAS 上是 `mawk`，本地 WSL 是 `gawk 5.2.1`。**gawk 不复现，mawk 在特定输出格式下才触发**，
所以本地测试全绿、NAS 上却真实报错。属于典型的"测不出但会炸"。

**修复（双保险）**：

```bash
parse_rsync_stat() {
    local text="$1" label="$2" val
    val=$(printf '%s\n' "$text" | awk -F: -v pat="$label" '
        $1 ~ pat {
            gsub(/[^0-9]/, "", $2)
            if ($2 == "") { printf "0"; exit }
            printf "%s", $2          # ① printf 强制字符串，绕开 OFMT
            exit
        }')
    val="${val//[!0-9]/}"            # ② bash 二次过滤，剔除任何非数字
    printf '%s\n' "${val:-0}"
}
```

#### 缺陷 2（中）：`/vol00` 被 `/vol[0-9]*` 误排除

**现象**：`usb-set-ro.sh` 里这段排除逻辑按**挂载路径**判断"是不是内部盘"：

```bash
case "$m_dst" in
    /|/boot|/boot/*|/vol[0-9]*|/volume[0-9]*|/trim*)
        ... exit 0 ;;   # 直接跳过，不加只读锁
esac
```

但 fnOS 把外接卡挂载到 **`/vol00/SD_Card_Reader`**（或 `/vol00/Storage_Device`），
**`/vol0` 前缀正好命中 `/vol[0-9]*`** → udev 层的 `blockdev --setro` 被静默跳过。

**兜底还在**（`usb-backup.sh` 内部又执行了一次 `blockdev --setro`，日志里 `block_ro=1`），
但**从插入到脚本启动之间有一个无保护的窗口期**，fnOS 完全可能以 rw 挂载过一次。

**修复**：去掉 `/vol[0-9]*` 与 `/volume[0-9]*`：

```bash
/|/boot|/boot/*|/trim*)
```

**为什么安全**：`65-usb-autobackup-ro.rules` 本身已经用 `SUBSYSTEMS=="usb"` 过滤，
内部 SATA 盘根本进不到这个脚本；`mmcblk` 系统盘由 `/` 和 `/boot` 两条排除项拦住。

**验证效果**（修复前后日志对比）：

```
修复前： (无此行)
修复后：[01:13:44] [udev] 已锁定只读块设备 /dev/sdb  (ro=1)
        [01:13:44] [udev] 已锁定只读块设备 /dev/sdb1 (ro=1)
```

#### 缺陷 3（参数）：限速与超时不匹配实际硬件

| 参数 | 原值 | 现值 | 理由 |
|---|---|---|---|
| `RSYNC_BWLIMIT` | `20M` | **`45M`** | 旧读卡器实测只有 5.6 MB/s，20M 限速等于没限；换 USB 3.0 读卡器后实测 39–46 MB/s，20M 白白浪费一半带宽 |
| `RSYNC_TIMEOUT` | `30` | **`120`** | 偶发 USB 抖动恢复需要时间，30 秒太激进，一次抖动就判整批失败 |

配置迁移由 `postinst` 自动完成（`grep` 匹配旧值后 `sed` 替换），升级无需手工改 `/etc/usb-autobackup.conf`。

#### 真正的主因：读卡器硬件

**以上三个缺陷都是"帮凶"，真凶是读卡器。**

`kern.log` 里的铁证：

```
[5922.901883] sd 1:0:0:0: [sdb] tag#0 UNKNOWN(0x2003) Result: hostbyte=0x07 driverbyte=DRIVER_OK
[5922.901945] I/O error, dev sdb, sector 41216688 op 0x0:(READ)
[5923.020483] usb 3-1: reset high-speed USB device number 6 using xhci-hcd     ← USB 掉线被重置
[5925.311478] sd 1:0:0:0: [sdb] tag#0 access beyond end of device              ← 重置后旧 I/O 失效
[5925.362546] sd 1:0:0:0: [sdb] 249999360 512-byte logical blocks: (128 GB)    ← 设备重新枚举
```

**3 分钟内 4 次 `usb reset`**，每次重置后所有在途 I/O 变成 EIO。

**判定方法（重要）**：备份报 `Input/output error (5)` 时，先分清是**文件坏了**还是**链路断了**：

```bash
# ① 能不能读？（能读说明文件没问题）
head -c 1048576 "/vol00/xxx/某个报错的文件.mp4" | wc -c

# ② 内核有没有记录 USB 重置？（有就是硬件问题）
grep -iE 'usb.*reset|I/O error|access beyond end' /var/log/kern.log | tail -20

# ③ 顺序读速度多少？（低于 20 MB/s 就该怀疑链路）
dd if=/dev/sdb1 of=/dev/null bs=1M count=100 2>&1 | tail -1
```

三个都指向同一结论：**文件是好的，链路不稳**。

#### 实测对比（同一张卡、同一批文件）

| 项目 | 旧读卡器 Super Top SY-T18 | 新读卡器 Prolific PL2731 |
|---|---|---|
| USB 版本 | 2.0（`VID:PID 14cd:1212`） | 3.0（`VID:PID 067b:2731`） |
| 顺序读 | **5.6 MB/s** | **56.5 MB/s** |
| 顺序写 | — | **75.5 MB/s** |
| 3 分钟内 USB 重置 | **4 次** | **0 次** |
| 备份结果 | `rc=23` 失败，卡在 27 GB | **`rc=0` 成功** |

**最终一次完整备份的实测数据**：

```
[01:13:46] 扫描总计: 媒体 768 个 / 其它 14 个 | 本次待传增量: 47 个文件 (33659MB)
[01:13:46] 空间预检通过: 需 35707MB <= 剩余 916505MB
[01:13:46] 【媒体】 ... (待传 45 个, bwlimit=45M)
[01:28:13] 完成 media_rc=0 other_rc=0 | 本次新增47个(33659MB) | 累计: 图片688 视频182 其它26
```

- 33.6 GB / 47 文件，**14 分 27 秒**，rsync 自报 **39.46 MB/s**
- `EIO 次数 = 0`
- 待传 47 个，新增 47 个，**一个不多一个不少**

**读卡器选型建议**：认准 `USB 3.0` + 主控 `Prolific` / `Realtek`；
避开超廉价 `Super Top` 类 USB 2.0 读卡器，尤其是长时间大文件读取场景。

### v7.2.3：eMMC 开机硬保护与整盘设备支持

1. **修复开机早期误锁系统盘隐患**：开机早期 `/proc/mounts` 尚未出现 `/` 时，旧版 `usb-set-ro.sh` 仅靠挂载点排除可能漏掉 `mmcblk1`。现改为在 `65-usb-autobackup-ro.rules` 移除 `mmcblk` 触发，并在 `usb-set-ro.sh` 入口直接硬排除 `mmcblk0/1/2` 与 `*boot*`/`*rootfs*`，同时精准恢复 `/vol[1-9]` 存储池排除（不误伤 `/vol00`）。
2. **兼容无分区表整盘设备**：在 `90-usb-autobackup.rules` 与 `usb-scan-all.sh` 中补齐整盘 `sd[a-z]`（`TYPE=disk`）识别规则，直接格式化为 exFAT 的无分区表 U 盘/卡也能正常触发备份。

---

## 五、设计决策

### 1. 为什么目录名按 UUID 而不是设备名

`sdb1` / `sdc1` 随 USB 口变化。第一次插 `sdb1`，换个口变 `sdc1`，会建两个目录。

**做法**：每个目标目录下写 `.usb-autobackup-id` 存 UUID。新设备插入时
扫描所有子目录找匹配的 UUID，找到就复用。

**绝对不要删 `.usb-autobackup-id`** —— 删了下次插卡会建重复目录。

### 2. 为什么排除系统盘

udev 规则原本匹配 `mmcblk[0-9]p[0-9]*`（为支持板载 SD 槽），
结果把 NAS 自己的 eMMC（`mmcblk1p1`=/boot, `mmcblk1p2`=rootfs）备份了，
每次开机往 `/vol1/USB-Backup/` 塞 27.6 GB。

**做法**：脚本开头用 `findmnt -no SOURCE /` 找根分区，用 `ROOT_DISK` 前缀匹配拒绝。

### 3. 为什么两个 rsync 而不是一个

单次 rsync + `--include` 白名单会把非媒体文件也带进相册目录。
两遍：第一遍只传媒体（进 `Photos/`），第二遍传其余（进 `U盘备份/`）。

**代价**：源卡被读两遍。对 5000 文件的卡，多约 2 秒。

### 4. 为什么 chown 1000

fnOS 相册服务以 UID 1000（`ZYJ`）运行。root 创建的文件对它是不可见的，
相册里显示为空白。所以每次备份后：

```bash
chown -R 1000:root "$TARGET"
chmod -R u+rwX,go+rX "$TARGET"
```

### 5. 为什么备份目标必须在 `/vol1/1000/Photos/` 下

fnOS 相册只索引**已注册的库目录**。`Photos` 被标记为「备份位置」。
放在别处（如 `U盘备份/`）相册扫不到。

**结构变了之后**要手动触发：相册齿轮 → 文件夹管理 → 扫描全部。

---

## 六、故障排查

| 现象 | 可能原因 | 处理 |
|---|---|---|
| 插卡无反应 | 接触不良 / 插错 USB 口 | 换口重插，看读卡器灯 |
| 外接存储反复出现/消失 | v6.2 及更早的 remount 冲突 | **升级到 v7.0 及以上** |
| 备份了但相册看不到 | 权限 / 未扫描 | `ls -l` 看属主；相册里扫描全部 |
| 卡提示需要格式化 | exFAT 引导区损坏 | `chkdsk X: /f`，数据通常无损 |
| 部分视频没备份 | 扩展名大小写 / 中文名 | 确认跑的是 v7.0 及以上，看日志 `待传媒体 N 个` |
| **备份报 `Input/output error (5)`** | **读卡器 USB 链路不稳（见 v7.2.2）** | 先 `head -c 1M` 试读该文件；再 `grep usb.*reset /var/log/kern.log`；有 reset 就是硬件问题，**换 USB 3.0 读卡器** |
| **空间预检日志出现 `syntax error`** | v7.2.1 及更早的 `parse_rsync_stat` 缺陷 | **升级到 v7.2.2** |
| **udev 日志没有 `已锁定只读块设备`** | v7.2.1 及更早的 `/vol*` 误排除 | **升级到 v7.2.2**；正常应出现两行（整盘 + 分区） |
| 看到 `_BACKUP_FAILED.txt` | 空间不足或读卡器 I/O 错误 | **严禁删卡或格式化**，查 `/var/log/usb-backup.log` |
| 目录重复出现 | UUID 标记丢失 | 检查 `.usb-autobackup-id` |
| 定时器不跑 | 未 enable | `systemctl enable --now usb-scan-all.timer` |
| 备份完不卸载 | 复用了 fnOS 挂载点（`WE_MOUNTED=0`） | 正常；按回执提示在 fnOS 点击「安全弹出」后再拔卡 |

### 关键日志行

```bash
tail -50 /var/log/usb-backup.log
```

正常的一次备份（v7.2.2 实测）：

```
[01:13:44] [udev] 已锁定只读块设备 /dev/sdb  (ro=1)
[01:13:44] [udev] 已锁定只读块设备 /dev/sdb1 (ro=1)
[01:13:46] ===== 开始备份 /dev/sdb1 (UUID=3761-3264, FSTYPE=exfat, 122054MB) =====
[01:13:46] 挂载确认: /vol00/SD_Card_Reader  opts=ro,relatime,...  block_ro=1  we_mounted=0
[01:13:46] 相册目录按 UUID 复用: /vol1/1000/Photos/U盘导入/sdb1_3761-326
[01:13:46] 扫描总计: 媒体 768 个 / 其它 14 个 | 本次待传增量: 47 个文件 (33659MB)
[01:13:46] 空间预检通过: 需 35707MB <= 剩余 916505MB
[01:13:46] 【媒体】 /vol00/SD_Card_Reader/ -> .../sdb1_3761-326/ (待传 45 个, bwlimit=45M)
[01:28:13] 完成 media_rc=0 other_rc=0 | 本次新增47个(33659MB) | 累计: 图片688 视频182 其它26
[01:28:13]   相册: /vol1/1000/Photos/U盘导入/sdb1_3761-326
[01:28:13]   备份: /vol1/1000/U盘备份/sdb1
[01:28:13] ===== 结束 =====
```

**四个必看的健康信号**：

| 信号 | 含义 |
|---|---|
| `[udev] 已锁定只读块设备 ... (ro=1)` | 块设备层只读生效，物理上不可能写坏卡 |
| `空间预检通过: 需 N MB <= 剩余 M MB` | 增量预检正常（若出现 `syntax error` 说明是 v7.2.1 及更早） |
| `本次待传增量: N 个文件` 与 `本次新增 N 个` **数字一致** | 一个不落 |
| `media_rc=0 other_rc=0` | 全部成功 |

**返回码含义**：`0`=全部成功，`23`=部分文件未传输（常见于读卡器链路问题），`24`=文件在传输中消失，`20`=被信号中断。

### 危险信号

```
!! 只读挂载失败，放弃（不冒险用读写模式）
!! 系统挂载点是读写模式，卸载后改只读重挂
!! 最终挂载不是只读，为安全起见放弃
```

看到这些说明有设备没备份成功，但**卡不会被损坏**——这是设计意图。

---

## 七、怎么改

### 改媒体扩展名白名单

编辑 `/usr/local/sbin/usb-backup.sh`（或仓库中的 `nas/bin/usb-backup.sh`），找到 `IMAGE_EXTS` 与 `VIDEO_EXTS` 数组。
v7.0 由这两个数组统一生成大小写不敏感的 `find` 规则，修改一处即可同时覆盖拷贝清单与统计计数。

### 改配置参数（无需改脚本）

直接编辑 `/etc/usb-autobackup.conf`（模板见 `nas/config/usb-autobackup.conf.example`），可调整 `MEDIA_ROOT_NAME`、`OTHER_ROOT_NAME`、`TARGET_UID`、`MIN_FREE_MB`、`VERIFY` 等参数。

### 改定时扫描间隔

```bash
sudo nano /etc/systemd/system/usb-scan-all.timer
# OnUnitActiveSec=2min  →  30s / 10min
sudo systemctl daemon-reload
sudo systemctl restart usb-scan-all.timer
systemctl list-timers usb-scan-all.timer
```

### 部署与升级（推荐 D + B：`.deb` + SSH）

配置好 `nas/tools/bootstrap-ssh.sh`（自动写入 SSH 公钥与最小权限 `/etc/sudoers.d/usb-autobackup`）后，日常更新只需在本机执行一条命令：

```powershell
.\scripts\deploy-deb.ps1 -Dev
```

脚本会自动完成：`bash -n` 语法校验 → `scripts/build-deb.py` 生成跨架构 `.deb` → `scp` 传至 NAS `/tmp` → `sudo dpkg -i --force-confdef --force-confold` 安装并输出 `dpkg -s` 与定时器状态。

若需走过渡期的 Docker + `nsenter` 通道，请使用参数化的 `nas/tools/scan-deploy.sh`（通过 `SRV="http://<电脑IP>:8091"` 传入）。

---

## 八、回滚

每次部署都自动备份旧版：

```bash
ls -lh /usr/local/sbin/usb-backup.sh.bak-*
```

回滚：

```bash
sudo cp -a /usr/local/sbin/usb-backup.sh.bak-20261130-204141 /usr/local/sbin/usb-backup.sh
sudo bash -n /usr/local/sbin/usb-backup.sh
```

**历史归档版本**（均已移至 `archive/history/`）：

- `usb-backup-v63.sh` — v6.3 移除 remount 版
- `usb-backup-v62.sh` — v6.2 find 清单初版
- `usb-backup-v61.sh` — v6.1 remount 版
- `usb-backup-v6.sh` — v6 只读加固初版
- `usb-backup-v1.sh` — 最早期基线（含裸挂载回退，仅供对照勿使用）

---

## 九、未验证项

| 项目 | 风险 | 说明 |
|---|---|---|
| **重启持久化** | 低 | `enable` 已执行，软链接已在，但没实际重启验证过 |
| **相机 PTP 导入** | 中 | gphoto2 已装，从未接相机实测 |
| **板载 SD 槽** | 中 | 规则匹配 `mmcblk`，系统盘已排除，但没插过卡 |
| **离线运行** | 低 | 全部组件本地，但没在断网状态完整跑过一轮 |

**建议做一次完整验证**：拔网线 → 重启 → 插卡 → 等 5 分钟 → 拔卡 → 联网检查。

---

## 十、本次会话踩过的坑（供未来参考）

1. **`desktop_control` 的 `type` 对 fnOS 的 Vue 输入框无效** —— 换用已存在目录绕过
2. **Edge 下载目录是 `D:\Downloads`** 不是用户目录下的 `Downloads`
3. **fnOS 弹窗的确认按钮点不动** —— 用容器 `rm` 代替界面删除
4. **`tr` 在 UTF-8 locale 下报 range 错误** —— 加 `LC_ALL=C`
5. **`Set-Content` 写 UTF-8 带 BOM** —— 用 `[System.IO.File]::WriteAllText` + `UTF8Encoding($false)`
6. **rsync rc=23 不会中断脚本** —— 必须主动检查返回码
7. **`.THM` / `.LRV` 是相机缩略图** —— 要排除，否则相册里一堆无法预览的小文件
8. **exFAT 损坏≠数据丢失** —— `chkdsk /f` 能修引导区，先别格式化
