# 系统调度面板 · Alone_panel

> KernelSU 模块 · 游戏自动锁 120 帧 / 温控优先 / 日用·均衡·省电三档 / 智能保活 / 可视化 WebUI

| 项目 | 说明 |
|---|---|
| 模块 ID | `Alone_panel` |
| 模块名称 | 系统调度面板 |
| 当前版本 | v1.5.3 (versionCode 22) |
| 作者 | **酷安ID陈神** |
| 实测环境 | 小米 15 Ultra · HyperOS 4.0 (Android 17) · KernelSU 3.3.2 (uapi 7) |
| 安装包 | [release/Alone_panel-v1.5.3.zip](release/Alone_panel-v1.5.3.zip) |

---

## 这是什么

很多卡顿和掉帧不是性能不够，而是系统"太爱管闲事"：MIUI 会把游戏误判成视频场景直接压到 60Hz，温度一上来温控又把大核砍到 1.69GHz。

这个模块的调度思路一句话：**该快的地方锁死，该省的地方放开。**

- 游戏内：自动识别、锁 120Hz、大核峰值限频控温、WALT 调频缓冲
- 日常：自适应刷新 + idle 降帧，把高刷用在刀刃上
- 外加：常用应用自动保活（微信固定）、系统精简（可逆）、dex2oat 编译降权、日志降噪
- 全部改动**自动快照、可一键还原**，卸载模块即全量恢复

---

## 功能一览

### 1. 游戏自动识别 · 锁 120 帧
守护每 3 秒轮询前台应用，进游戏自动锁定刷新率，退出自动释放（带 3 次防抖，切后台回消息不会误释放）。

同时关闭 MIUI 的「视频场景降帧」总闸（`ro.vendor.display.video_or_camera_fps.support`）——它曾把王者误判成视频场景（`DisplayFrameSetting: onVideoFpsChange`）压到 60Hz。

- 内置：王者荣耀、王者前瞻版、和平精英、LOL手游、COD、原神、星穹铁道、和平精英（osgame）
- 面板可增删游戏包名
- 实测：游戏内 15 秒连续 6 次采样全部 **120.00Hz**

### 2. 温控优先 · 大核限频
游戏内把大核峰值压到推荐档 **2.84GHz**（王者 120 帧够用，4.32GHz 冲频区全是纯发热）。

- 六档可选：2.25 最凉 / 2.65 均衡 / **2.84 推荐** / 3.07 偏性能 / 3.51 高性能 / 不限制
- 退出游戏自动解除
- **只往下压、不抬高**：`mi_thermald` 压得更低时完全让位，硬件保护始终优先
- 本机前后对比：电池 41.3 → 37.8°C、SoC 59 → 34°C（非严格控变量实验，仅供参考）

### 3. 日用 / 均衡 / 省电 一键切换

| 模式 | 保活应用 | WALT 升频缓冲 | 游戏大核上限 | dex uclamp |
|---|---|---|---|---|
| **日用** | 微信固定 + 自动识别常用 Top4 + Maple Code | 4000µs | 2.84GHz | 50% |
| **均衡** | 微信 / QQ / 支付宝 | 6000µs | 2.65GHz | 50% |
| **省电** | **仅微信 + Maple Code**（其余应用限制后台） | 10000µs | 2.25GHz | 30% |

- **微信在三档中都固定保活**，通知不会漏
- 省电档对离开名单的应用：移出 Doze 白名单 + `RUN_ANY_IN_BACKGROUND=ignore` + 桶位降到 rare + 强制停止
- 切回其它档自动恢复原状（可逆）
- 每档的保活名单单独记忆，可手动增删

### 4. 常用应用 · 按使用习惯自动保活
- 去重写死名单：读取系统 `usagestats` 的 `ACTIVITY_RESUMED` 事件，按近 24h 启动次数自动选出常用第三方应用（排除系统、桌面、游戏包）
- 微信固定第一 + Maple Code
- 三重加固：Doze 白名单 + 后台运行 allow + 关闭自动撤权 + Standby 桶位回豁免
- 守护每 5 分钟复查，被系统降级会自动拉回
- 面板有「重新识别常用应用」按钮

### 5. 日常自适应刷新
- 不在游戏里 → 恢复自适应：idle 降帧、触摸降帧、HAL 自刷新全部保留
- `is_smart_fps=0`、`match-content-frame-rate-pref=never`
- 不再全局硬锁 120Hz
- 游戏运行中绝不改写刷新率设置（见「已知问题」）

### 6. WALT 双簇调频缓冲
- `up_rate_limit_us`：日用 4000µs / 均衡 6000µs / 省电 10000µs
- `down_rate_limit_us`：20000µs（缓落防抖）
- 覆盖 policy0 + policy6（大小核簇）
- 面板滑杆即调即生效

### 7. 系统精简 · 可逆禁用
- 禁用：`com.xiaomi.joyose`、`com.miui.bugreport`、`com.xiaomi.simactivate.service`
- 此前已禁用的 powerkeeper / analytics / mtb / misightservice 保持不动
- 全部走 `pm disable-user`（可逆），卸载或还原即恢复
- 小爱 / 负一屏 / 快搜等用户可见功能默认不动

### 8. 后台编译降权 (dex2oat)
- `cpu.idle=1` 仅空闲时运行、`uclamp.max` 50%（省电档 30%）、`cpu.shares` 可调
- 前台 top-app 5120 不受影响

### 9. 日志降噪
- 静默 13 个高频调试 tag（SDM、MiSensorServiceImpl 等）
- logd 环形缓冲 2 MiB → 256 KiB（面板可改）
- 警告与错误日志完整保留

### 10. 可视化面板 · 一切可还原
- KernelSU 原生 WebUI（不占端口）
- 每项功能独立开关，关闭即还原
- 「使用模式」三档一键切换
- PSI 压力徽章（CPU / 内存 / IO）
- 打开面板有专属欢迎动画（自动识别设备商品名）
- 首次应用自动快照原值；一键还原 / 卸载模块全量恢复
- 守护进程 30 秒巡检漂移，重启自动恢复
- 看门狗（watchdog）：守护进程异常退出或心跳卡死（>120 秒）时 30 秒内自动拉起；面板可一键「重启看门狗」

---

## 截图

| | |
|:---:|:---:|
| ![01](screenshots/Alone_panel_01.png) | ![02](screenshots/Alone_panel_02.png) |
| ![03](screenshots/Alone_panel_03.png) | ![04](screenshots/Alone_panel_04.png) |
| ![05](screenshots/Alone_panel_05.png) | ![06](screenshots/Alone_panel_06.png) |
| ![07](screenshots/Alone_panel_07.png) | ![08](screenshots/Alone_panel_08.png) |

全功能单张海报：[screenshots/poster.png](screenshots/poster.png)

---

## 安装

1. 确认已安装 **KernelSU**（或兼容分支）并已获取 root
2. 下载 [release/Alone_panel-v1.5.3.zip](release/Alone_panel-v1.5.3.zip)
3. KernelSU 管理器 → 模块 → 安装 → 选择 zip → 重启
4. 重启后进入 模块 → **系统调度面板** → 打开（进入 WebUI 面板）

> 分发包为 AES-256 加密分发版，安装时由内置解密器自动解密展开，无需输入密码。

---

## 使用说明

- 打开面板即可看到「使用模式」卡片：**日用 / 均衡 / 省电** 一键切换，即时生效
- 每张卡片右上角有开关：关闭即还原该项的全部改动
- 保活卡片里可增删包名，或点「重新识别常用应用」
- 温控优先卡片可切换大核峰值档位
- 底部按钮：**全部应用** / **一键还原**（双击确认）
- 卸载模块会自动还原全部改动

---

## 兼容性说明

| 部分 | 说明 |
|---|---|
| 模块结构、WebUI、快照还原 | 通用，KernelSU / SukiSU 均可识别 |
| 游戏自动识别、常用应用保活 | 基于 AOSP 机制（usagestats / deviceidle / appops / standby-bucket），通用 |
| 组件禁用、日志降噪 | 通用 |
| MIUI 刷新率策略（video_or_camera_fps、mi_sf.*、fps.switch.*） | **仅小米 HyperOS**，其它品牌无这些属性 |
| WALT 调频缓冲 | 仅高通 + WALT 内核（`/sys/.../policy*/walt/` 存在时生效，否则自动跳过） |
| 温控大核限频 | 按本机簇编号写 `policy6`，其他 SoC 簇编号不同时可能不生效 |
| dex2oat cgroup | 需 `/dev/cpuctl/dex2oat` 存在，否则自动跳过 |

**已在 Xiaomi 15 Ultra / HyperOS 4.0 / Android 17 实测通过**；其他小米机型理论可用但未实测；**非小米机型不建议刷**（大量 MIUI 专有逻辑失效）。

### 已知问题（已修复记录）
- v1.2.2 修复：游戏运行中改写刷新率 settings 会触发 MIUI 显示组/密度切换 → Activity relaunch → Unity 游戏 `killProcess` 闪退。现在游戏内守护只做 sysfs 限频，绝不写刷新率 settings。
- v1.2.2 修复：历史残留守护进程（旧版脚本）导致游戏被切显示模式。现改用 `setsid` 独立会话启动并清理残留。

---

## 从源码构建

仓库内 `module.prop` / `customize.sh` / `service.sh` / `uninstall.sh` / `scripts/` / `webroot/` 即模块明文源码，可直接打包：

```sh
zip -r Alone_panel.zip module.prop customize.sh service.sh uninstall.sh scripts webroot
```

`release/Alone_panel-v1.5.3.zip` 为加密分发版（AES-256-CBC，密钥内嵌于安装器自动解密；详见 `tools/stdec.c`）。

---

## 目录结构

```
Alone_panel/
├── module.prop            # 模块信息
├── customize.sh           # 安装钩子（安装页署名 + 免责声明）
├── service.sh             # 开机恢复全部策略
├── uninstall.sh           # 卸载自动还原
├── scripts/
│   ├── util.sh            # 公共函数（快照、状态读取、常用应用识别）
│   ├── apply.sh           # 应用各项功能
│   ├── restore.sh         # 从快照还原
│   ├── status.sh          # 输出 WebUI 状态 JSON
│   ├── cli.sh             # 命令分发（WebUI 通过它操作）
│   ├── daemon.sh          # 守护进程（3s 游戏检测 + 30s 漂移巡检）
│   ├── daemon_lib.sh      # 守护/看门狗生命周期校验（PID/心跳/单例锁）
│   ├── watchdog.sh        # 看门狗：守护退出或心跳卡死时自动拉起
│   ├── bgjob.sh           # 更新后台任务（下载/校验/安装，含白名单同步）
│   ├── update.sh          # 更新检查/下载/信任白名单
│   ├── cpufreq.sh         # CPU 集群频率列表/设置/回读校验
│   ├── cpulock.sh         # 持续重写锁定（可选激进抢占模式）
│   ├── thermal.sh         # thermal zone 温度读取/告警 + mi_thermald 控制
│   └── cpupage.sh         # CPU 频率调试二级页数据源
├── webroot/index.html     # KernelSU WebUI 可视化面板
├── screenshots/           # 8 张功能卡片 + 海报
├── tools/                 # 加密工具 stdec.c、卡片生成脚本
└── release/               # 构建产物 zip
```

---

## 更新日志

### v1.5.3
- **新增 CPU 频率调试二级页面**（首页「CPU频率调试」进入，返回即回首页）：
  - 按簇设置 `scaling_min_freq` / `scaling_max_freq`，只用内核暴露的合法档位（不超频），写入后立即回读校验
  - **持续重写锁定**：后台轮询比对并重写被回滚的频率，可切换「激进抢占模式」（150ms + 写入重试 3 次，默认关闭维持 300ms）
  - 状态明确区分「写入成功但被性能锁抢占回滚」，并说明原版澎湃 OS perflock 优先级高于直接改写频率
  - **温度监控与告警**：读取全部 thermal zone，按 CPU/GPU/电池/主板分类，超阈值页面醒目告警
  - **暂停厂商温控 mi_thermald**：小米机型专属，非小米设备自动置灰并提示不支持
  - 页面顶部加入免责声明；功能开关状态跟随持续重写锁定运行状态
  - 异步读取、分批渲染、防抖防卡顿优化
- 移除「本机测试」措辞，作为通用发布版本打包分发
- 修复守护进程状态文件丢失导致的误判与 `settings get` 失败误触发漂移重写

### v1.5.2
- **修复白名单同步在 CDN 缓存旧文件时提前停止的问题**：逐个源解析 `trusted.sha256`，直到某个源确实包含目标版本才采用（旧逻辑拿到空版本也 break）

### v1.5.1
- **修复 v1.5.0 的更新白名单同步**：`sync_trust` 改为多源回退（jsDelivr 优先，raw.githubusercontent.com / gh-proxy 兜底），国内网络下下次面板内更新也能自动获取仓库白名单
- 发布包与仓库 `trusted.sha256` 可共存多个版本条目（v1.5.0、v1.5.1）

### v1.5.0
- **更新白名单开箱即用**：安装器在刷入时把本安装包的 SHA-256 登记到本地 `trusted.sha256`；面板内下载更新时若本地没有该版本记录，会从仓库 `trusted.sha256`（GitHub 官方 HTTPS）同步对应版本的 SHA-256 后再校验，校验通过才允许安装
- **新增看门狗自动拉起**：守护进程异常退出或心跳卡死（心跳超过 120 秒未更新，进程无响应）时，看门狗会在 30 秒内强制清理并重新拉起守护；面板守护卡片显示看门狗状态并可「重启看门狗」
- **守护生命周期加固**：`flock` 单例锁防止并发双开、心跳文件、PID 启动时间校验、`dumpsys -t 2` 超时、退出清理与 `daemon.userstop` 标记（手动停止不会被看门狗误拉起）
- **更新安全加固**：下载/安装前按本地 `trusted.sha256` 白名单校验包 SHA-256；版本号字符集校验；安装前二次校验；未信任版本直接拒绝
- **稳定性/兼容性**：帧率解析兼容 `120` / `120.0` / `120.00`；WebUI 状态缓存与更新检查互斥锁；`update.state` 通知去重

### v1.4.4
- **修复加密安装包安装后只剩空壳（WebUI 入口消失）**：v1.4.0~v1.4.3 的发布包误用了明文版 customize.sh，缺少解密 payload 步骤
- 安装器新增展开完整性校验：缺 scripts/webroot 直接 abort，不再静默装残
- 构建脚本固化（build_dist.sh），输出前自动校验安装器含解密步骤

### v1.4.3
- **修卡顿**：后台检查任务加互斥锁（此前每次开面板/点检查都会新起一个 bgjob，多个并发把设备拖慢）
- 版本探测改为 5 个源并发 curl（总耗时=最慢一个，不再 5×5 秒串行）
- 加载遮罩不再全屏拦截，改为底部小提示条，下载期间仍可正常操作
- 欢迎动画 1.8 秒（原 3.6 秒），下载轮询上限收紧
- 守护的更新检查复用同一份并发探测结果，并把结果写入 update.info 供面板即时显示

### v1.4.2
- **修复点更新按钮后卡屏**：下载地址文件名拼错（漏 `v` 前缀）导致 404、失败重试拖很久
- 遮罩保险：updl 增加异常捕获，遮罩点击可关闭 + 180 秒自动超时，不再锁死界面
- 404 不再重试（立刻换下一镜像），下载失败状态加 stale 检测

### v1.4.1
- **更新源新增国内直连镜像（jsDelivr）**：国内网络无需翻墙即可检查更新、下载安装包
- 版本探测走 jsDelivr API 取最新 tag，避免 CDN 缓存导致漏更新
- 镜像按可用性自动降级：jsDelivr → fastly/gcore → gh-proxy → GitHub

### v1.4.0
- **新增版本更新推送**：守护每 5 分钟检查 GitHub Release，发现新版本自动发系统通知
- 面板新增「版本更新」卡片：版本对比、公告展示、一键下载并安装
- 更新源 `update.json`（可自定义公告文案与下载地址）
- 修复 WebUI 卡屏：`ksu.exec` 改用异步回调 + 状态缓存 + 批量查询
- 性能优化：切换模式 7.6s → 30ms，状态读取 1.8s → 64ms

### v1.3.1
- 日用档改为「微信固定 + 自动识别常用软件（近 24h 启动 Top4）+ Maple Code」
- 新增 `detectcommon` 命令与面板「重新识别常用应用」按钮

### v1.3.0
- 新增「日用 / 均衡 / 省电」三档模式一键切换（可逆）
- 省电档：仅保微信通知，其余应用真正限制后台
- 每档保活名单独立记忆

### v1.2.2
- 修复游戏闪退（游戏内不写刷新率 settings）
- 修复残留守护进程；守护改用 setsid 启动
- WebUI 增加功能卡片、PSI 徽章

### v1.2.1
- 作者署名改为「酷安ID陈神」，安装页/WebUI 加免责声明
- 模块改名：名称「系统调度面板」、ID `Alone_panel`、分发包 `Alone_panel.zip`
- 改为 AES-256 加密分发

### v1.2.0
- 新增温控优先档（游戏内大核限频六档）
- WALT 升频缓冲调优

### v1.1.0
- 游戏自动识别锁 120 帧
- 关闭视频场景误判总闸
- 日常自适应刷新

### v1.0.0
- 首个版本：刷新率策略、智能刷新关闭、组件精简、WALT、保活、dex2oat 降权、日志降噪、WebUI、快照还原（原 ID `sys_tune_panel`）

---

## 免责声明

1. 本模块涉及刷新率 / 调频 / 组件禁用等系统级修改，**刷入即视为已知晓并自愿承担全部风险**。
2. 不同机型 / ROM 兼容性不同，可能出现耗电增加、卡顿、功能异常甚至无法开机等情况，**请先备份**。
3. 作者不对因使用本模块造成的任何数据丢失、设备损坏或其他损失承担责任。
4. 本模块仅供学习交流，**禁止二次售卖与冒名分发**。
5. 温控保护（`mi_thermald`）始终优先，请勿自行强解。

如遇异常：卸载本模块即可自动还原全部改动；无法开机请用救砖模块 / recovery 删除模块目录。

---

## 许可

非商业学习交流许可（见 [LICENSE](LICENSE)）：允许个人学习、修改、非商业分享；禁止任何形式的商业售卖。

**作者：酷安ID陈神**
