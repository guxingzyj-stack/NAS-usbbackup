# NAS USB 自动备份

项目维护仓库为 [guxingzyj-stack/NAS-usbbackup](https://github.com/guxingzyj-stack/NAS-usbbackup)，远程名为 `origin`，主分支为 `main`。

- 每次完成项目修改后，运行相关检查，审查差异，提交本次修改并推送到 GitHub。推送后核对远端分支是否包含该提交。
- 仅提交项目源码、配置示例、测试、文档和打包脚本。构建产物存放在 `dist/`。凭据、实际运行配置、日志和备份数据不进入仓库。
- 遇到远端新增提交时，先获取远端历史并按正常 Git 流程整合。保留既有提交，避免强制推送。
- 在 Windows 的 NAS 共享目录操作时，如果 Git 报告所有权不匹配，为当前 Git 命令指定该仓库的 `safe.directory`，只信任此项目路径。
