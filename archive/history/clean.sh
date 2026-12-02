#!/usr/bin/env bash
# 一次性清理：临时 Docker 项目目录 + 诊断日志
LOG=/vol1/1000/Photos/_clean.txt
exec > "$LOG" 2>&1

echo "=== 清理前 ==="
ls -la /vol1/1000/ | grep -E 'docker-|Photos|U盘备份'

echo
echo "=== 1. 删除临时 Docker 项目目录 ==="
for d in docker-diag docker-fix docker-fix2 docker-v3 docker-v4 docker-v5; do
    p="/vol1/1000/$d"
    if [ -d "$p" ]; then
        echo "  删除 $p"
        rm -rf "$p"
        [ -d "$p" ] && echo "    !! 仍然存在" || echo "    ok"
    else
        echo "  $p 不存在，跳过"
    fi
done

echo
echo "=== 2. 删除 Photos 下的诊断日志 ==="
for f in _diag.txt _fix.txt _fix2.txt _v4.txt _v5.txt; do
    p="/vol1/1000/Photos/$f"
    if [ -f "$p" ]; then
        sz=$(du -h "$p" | cut -f1)
        rm -f "$p"
        echo "  删除 $f ($sz)"
    fi
done

echo
echo "=== 3. 清理后 ==="
ls -la /vol1/1000/

echo
echo "--- Photos 目录 ---"
ls -la /vol1/1000/Photos/

echo
echo "--- U盘备份 目录 ---"
ls -la /vol1/1000/U盘备份/ 2>/dev/null || echo "(空或不存在)"

echo
echo "--- Photos/U盘导入 目录 ---"
ls -la "/vol1/1000/Photos/U盘导入/" 2>/dev/null

echo
echo "=== 4. 磁盘 ==="
df -h /vol1 | tail -1

echo
echo "=== 5. 保留的 Docker 项目（关键，勿删）==="
echo "  usb-autobackup     -> /vol1/1000/U盘备份"
echo "  usb-autobackup-v2  -> /vol1/1000/Photos"

echo
echo "############ 清理完成 ############"
