系统调度面板 Alone_panel V2.0.45 正式版

KernelSU 模块 · 游戏自动锁最高刷新率 / 温控优先限频 / 日常与游戏各自四档独立上限 / 消息白名单保活 / 可视化 WebUI

## 这版只修一件真问题

**面板「确认安装」免重启铺包时，偶发出现「版本号已经是新版、但 scripts 里少一个 daemon_lib.sh，后台服务起不来」**，面板报：

```
can't open '/data/adb/modules/Alone_panel/scripts/daemon_lib.sh': No such file or directory
```

V2.0.45 把这条路径整个焊死：

1. **铺文件从 cp -a 改成同分区 mv**：整目录 rename 是原子操作，要么新目录全部到位、要么旧目录还在，物理上不会再出现「只铺了一半」。
2. **铺完按包内清单逐个比对文件大小**：用 unzip -l 生成清单，对每个文件比 stat -c %s，只要有一个不存在或大小不对，整块回滚并报出具体文件名。
3. **后台服务重启失败也回滚**：确认 pid 起得来才算成功；起不来就把备份搬回去、把旧版服务重新拉起，绝不留下「文件是新的、服务是死的」。
4. **重启前先 sh -n 检查新 cli.sh 语法**；包内缺少关键脚本（cli/util/daemon_lib/daemon/status/bgjob/online_install/hotfix/update + index.html + module.prop + service.sh）时直接拒装。
5. **util.sh 加载库文件前先判断是否存在**：缺了给中文提示——「模块文件不完整：缺 scripts/daemon_lib.sh，到『调试 → 版本更新』点一次确认安装即可」——不再抛 sh 的英文 can't open 报错。

## 已经遇到这个报错怎么办

不用卸载、不用重启手机。在面板「调试 → 版本更新」点一次「确认安装」（选 V2.0.45），铺完会自动重启后台服务；也可以直接用下面的命令覆盖。

## 下载

Alone_panel-V2.0.45.zip（38 文件 / 308,556 B）
sha256 6b330a0e19cf8c48948c579485ac034a701bd8acd03a65107673a85fb44b9cb9

## 卸载方式（先看这条）

卸模块请走面板「调试 → 卸载模块」，它会先逐项还原再卸载；若在 KernelSU 里直接卸载，请先到「调试 → 卸载前必做」点「一键还原全部改动」并确认逐项回读成功，卸载后建议重启一次。

versionCode 200450
