#!/usr/bin/env python3
# Alone_panel v1.3.1 推广卡片 v3 - 8 张合并大类版，1080x1440 @2x
import os, subprocess

OUT = "/workspace/cards_v3"
os.makedirs(OUT, exist_ok=True)

CSS = """
*{margin:0;padding:0;box-sizing:border-box}
html,body{width:1080px;height:1440px;overflow:hidden}
body{background:#0d191f;color:#f2f5f4;font-family:'Noto Sans CJK SC',sans-serif;padding:64px 72px;display:flex;flex-direction:column}
.mono{font-family:'Noto Sans Mono CJK SC',monospace}
header{display:flex;align-items:center;justify-content:space-between;padding-bottom:34px;border-bottom:2px solid #22333a}
.brand{display:flex;align-items:center;gap:18px;color:#8df0c0;font-weight:700;font-size:30px;letter-spacing:2px}
.pill{width:22px;height:38px;border-radius:8px;background:#8df0c0}
.page{color:#8a979c;font-size:28px;letter-spacing:6px}
h1{font-size:72px;font-weight:900;line-height:1.22;margin:52px 0 22px;letter-spacing:1px}
.sub{color:#9fb0b5;font-size:30px;line-height:1.55;margin-bottom:38px}
.panel{background:#15252b;border-radius:26px;padding:40px 44px;margin-bottom:36px}
.ptitle{color:#9fb0b5;font-size:26px;margin-bottom:22px}
.bigrow{display:flex;align-items:center;gap:28px}
.big{font-size:62px;font-weight:800}
.big.mint{color:#8df0c0}.big.orange{color:#ffb877}
.arrow{color:#8a979c;font-size:42px}
.bnote{display:flex;gap:100px;color:#8a979c;font-size:24px;margin-top:12px}
.kv{display:flex;justify-content:space-between;align-items:center;padding:14px 0;border-bottom:1.5px solid #22333a;font-size:28px}
.kv:last-child{border-bottom:none}
.kv .k{color:#9fb0b5}.kv .v{font-weight:700}
.kv .v.mint{color:#8df0c0}.kv .v.orange{color:#ffb877}
.hl{font-size:36px;font-weight:800;margin:4px 0 14px}
.hl.orange{color:#ffb877}.hl.mint{color:#8df0c0}
.body{color:#c3cfd2;font-size:27px;line-height:1.62;margin-bottom:14px}
.tagrow{display:flex;gap:14px;flex-wrap:wrap;margin:6px 0 16px}
.tag{background:#15252b;border:1.5px solid #2a3d44;color:#8df0c0;border-radius:999px;padding:9px 22px;font-size:24px}
.note{color:#8a979c;font-size:25px;line-height:1.58}
.spacer{flex:1}
footer{display:flex;justify-content:space-between;align-items:center;border-top:2px solid #22333a;padding-top:28px;color:#8a979c;font-size:25px}
footer .r{color:#8df0c0}
.modes{display:flex;gap:16px;margin-bottom:34px}
.mode{flex:1;background:#15252b;border:2px solid #22333a;border-radius:22px;padding:24px 16px;text-align:center}
.mode.on{border-color:#8df0c0;background:#122a26}
.mode .mn{font-size:36px;font-weight:800;color:#8df0c0}
.mode .md{font-size:23px;color:#9fb0b5;margin-top:6px}
.mode .ml{font-size:22px;color:#c3cfd2;margin-top:14px;line-height:1.55;text-align:left}
.mode .ml b{color:#8df0c0}
.two{display:flex;gap:20px}
.two .panel{flex:1}
"""

def card(idx, total, title, sub, inner):
    return f"""<!doctype html><html><head><meta charset="utf-8"><style>{CSS}</style></head><body>
<header><div class="brand mono"><div class="pill"></div>ALONE&nbsp;/&nbsp;15&nbsp;ULTRA</div><div class="page mono">{idx:02d}&nbsp;/&nbsp;{total:02d}</div></header>
<h1>{title}</h1><div class="sub">{sub}</div>
{inner}
<div class="spacer"></div>
<footer><div>小米 15 Ultra &nbsp;/&nbsp; HyperOS 4.0 &nbsp;/&nbsp; KernelSU</div><div class="r">酷安ID陈神</div></footer>
</body></html>"""

def kv(k, v, cls=""):
    return f'<div class="kv"><span class="k">{k}</span><span class="v {cls}">{v}</span></div>'

T = 8
cards = []

# 01 游戏自动锁帧
cards.append(card(1, T, "游戏自动锁 120 帧，退出自动释放",
 "守护每 3 秒识别前台应用，进游戏立即锁定刷新率。",
 f"""<div class="panel"><div class="ptitle">游戏内实测 · 15 秒连续采样</div>
 <div class="bigrow"><span class="big orange">60 Hz</span><span class="arrow">→</span><span class="big mint">120.00 Hz</span></div>
 <div class="bnote"><span>被 MIUI 场景降帧误判时</span><span>锁定后 6 次采样全 120</span></div></div>
 <div class="hl orange">关掉「视频场景误判」总闸。</div>
 <div class="body">MIUI 会把游戏画面误判成视频场景强制降帧（实测日志：DisplayFrameSetting onVideoFpsChange）。本模块关闭该误判开关，帧率不再来回跳。</div>
 <div class="tagrow"><span class="tag">王者荣耀</span><span class="tag">前瞻版</span><span class="tag">和平精英</span><span class="tag">LOL手游</span><span class="tag">COD</span><span class="tag">原神</span><span class="tag">星穹铁道</span><span class="tag">+ 自定义</span></div>
 <div class="note">退出带 3 次防抖判定，切后台回消息不会误释放；游戏运行中绝不改写刷新率设置。</div>"""))

# 02 温控优先
cards.append(card(2, T, "温控优先 · 砍掉纯发热区间",
 "游戏内限制大核峰值频率，退出自动解除。",
 f"""<div class="panel"><div class="ptitle">大核峰值 · 推荐档</div>
 <div class="bigrow"><span class="big orange">4.32 GHz</span><span class="arrow">→</span><span class="big mint">2.84 GHz</span></div>
 <div class="bnote"><span>冲频区间 = 纯发热</span><span>退出游戏自动解除</span></div></div>
 <div class="hl mint">六档可调，面板即调即生效。</div>
 <div class="tagrow"><span class="tag">2.25 最凉</span><span class="tag">2.65 均衡</span><span class="tag">2.84 推荐</span><span class="tag">3.07 偏性能</span><span class="tag">3.51 高性能</span><span class="tag">不限制</span></div>
 <div class="body">本机前后对比：电池 41.3 → 37.8°C，SoC 59 → 34°C（非严格控变量实验，仅供参考）。</div>
 <div class="note">只往下压、不抬高：mi_thermald 压得更低时完全让位，温控保护始终优先。</div>"""))

# 03 三档模式
cards.append(card(3, T, "日用 / 均衡 / 省电，一键切",
 "三种模式对应不同功耗取向，切换即时生效、可逆不残留。",
 f"""<div class="modes">
 <div class="mode on"><div class="mn">日用</div><div class="md">全功能</div><div class="ml"><b>微信固定</b>+自动识别<br>WALT <b>4000µs</b><br>游戏 <b>2.84GHz</b></div></div>
 <div class="mode"><div class="mn">均衡</div><div class="md">省心</div><div class="ml">微信/QQ/支付宝<br>WALT <b>6000µs</b><br>游戏 <b>2.65GHz</b></div></div>
 <div class="mode"><div class="mn">省电</div><div class="md">精简</div><div class="ml">仅保<b>微信</b>通知<br>其余限制后台<br>WALT <b>10000µs</b><br>游戏 <b>2.25GHz</b></div></div>
 </div>
 <div class="hl mint">省电档：不常用的应用真限制住。</div>
 <div class="body">离开保活名单的应用：移出 Doze 白名单 + 禁止后台运行 + 桶位降到 rare + 强制停止；切回其它档自动恢复原状。</div>
 <div class="note">微信在三档都保留保活，通知不会漏。每档保活名单单独记忆，可手动增删。</div>"""))

# 04 常用应用自动保活
cards.append(card(4, T, "常用应用，按习惯自动保活",
 "不写死名单：按近 24h 启动次数自动识别，微信固定第一。",
 f"""<div class="panel"><div class="ptitle">日用档自动识别结果 · 本机实测</div>
 {kv("固定保活", "微信 + Maple Code", "mint")}
 {kv("自动识别", "常用软件 Top 4", "mint")}
 {kv("Doze 白名单", "✓ 加入", "mint")}
 {kv("后台运行 / 自动撤权", "allow / 关闭", "mint")}
 {kv("Standby 桶位", "豁免", "mint")}
 </div>
 <div class="tagrow"><span class="tag">微信</span><span class="tag">KernelSU</span><span class="tag">爱玩机</span><span class="tag">阅读</span><span class="tag">支付宝</span><span class="tag">+ 自定义</span></div>
 <div class="note">统计源：系统 usagestats 的 ACTIVITY_RESUMED 事件；排除系统应用、桌面、游戏包。面板可一键「重新识别」，守护每 5 分钟复查。</div>"""))

# 05 刷新率自适应 + WALT
cards.append(card(5, T, "日常自适应 · WALT 调频缓冲",
 "高刷用在刀刃上，频率不乱跳。",
 f"""<div class="panel"><div class="ptitle">刷新率策略</div>
 {kv("游戏内", "锁定 120Hz", "mint")}
 {kv("日常 / 退出游戏", "自适应 + idle 降帧", "mint")}
 {kv("智能刷新率 is_smart_fps", "0 · 已关")}
 {kv("内容帧率匹配", "never", "mint")}
 </div>
 <div class="panel"><div class="ptitle">WALT 双簇调频缓冲</div>
 {kv("升频缓冲 up_rate_limit", "4000 µs（省电 10000）", "mint")}
 {kv("降频缓冲 down_rate_limit", "20000 µs · 缓落防抖", "mint")}
 </div>
 <div class="note">不再全局硬锁 120：idle 降帧、触摸降帧、HAL 自刷新全部保留，温度更低；守护 30 秒校验漂移，被改回自动重设。</div>"""))

# 06 系统精简 + 编译降权
cards.append(card(6, T, "系统精简 · 后台编译降权",
 "可逆禁用干预组件，dex2oat 只在空闲时干活。",
 f"""<div class="panel"><div class="ptitle">可逆禁用（disable-user，不是卸载）</div>
 {kv("com.xiaomi.joyose", "已禁用", "mint")}
 {kv("miui.bugreport / simactivate", "已禁用", "mint")}
 {kv("powerkeeper / analytics / mtb / misight", "保持禁用")}
 </div>
 <div class="panel"><div class="ptitle">dex2oat 后台编译降权</div>
 {kv("cpu.idle", "1 · 仅空闲运行", "mint")}
 {kv("uclamp 上限", "50% · 省电档 30%", "mint")}
 {kv("cpu.shares", "704 · 面板可调")}
 </div>
 <div class="note">卸载模块或一键还原自动恢复；小爱/负一屏/快搜等用户可见功能默认不动，需要可在面板添加。守护 5 分钟复查，被复活自动再禁。</div>"""))

# 07 日志降噪
cards.append(card(7, T, "日志降噪，保留警告与错误",
 "静默高频调试标签，缩小日志缓冲——只减噪音不减功能。",
 f"""<div class="panel"><div class="ptitle">logd 环形缓冲</div>
 <div class="bigrow"><span class="big orange">2 MiB</span><span class="arrow">→</span><span class="big mint">256 KiB</span></div>
 <div class="bnote"><span>调整前</span><span>调整后 · 面板可改</span></div></div>
 <div class="panel">
 {kv("静默高频 tag", "13 个 · SDM / MiSensor 等", "mint")}
 {kv("警告与错误日志", "完整保留", "mint")}
 </div>
 <div class="note">仅影响日志输出量，不影响任何功能；还原后 tag 级别恢复原值。不据此断言续航提升。</div>"""))

# 08 面板 + 可还原
cards.append(card(8, T, "可视化面板，一切可还原",
 "KernelSU 原生 WebUI：开关、滑杆、档位，全部改动带快照。",
 f"""<div class="panel">
 {kv("每项功能", "独立开关 · 关闭即还原", "mint")}
 {kv("三档模式", "一键切换 · 可逆", "mint")}
 {kv("首次应用", "自动快照全部原值", "mint")}
 {kv("一键还原 / 卸载模块", "全量自动恢复", "mint")}
 {kv("分发包", "AES-256 加密", "mint")}
 </div>
 <div class="hl mint">打开面板，先迎接尊贵的至尊机主。</div>
 <div class="body">开机欢迎动画自动识别设备商品名；PSI 压力徽章实时显示 CPU / 内存 / IO 健康度；守护进程 30 秒巡检漂移，重启自动恢复全部策略。</div>
 <div class="note">风险自负：涉及系统级修改，刷前备份；温控保护始终优先。仅供学习交流。</div>"""))

for i, h in enumerate(cards, 1):
    open(f"{OUT}/card{i:02d}.html", "w").write(h)

for i in range(1, T + 1):
    src, dst = f"{OUT}/card{i:02d}.html", f"{OUT}/Alone_panel_{i:02d}.png"
    r = subprocess.run(["chromium", "--headless=new", "--no-sandbox", "--disable-gpu",
        "--force-device-scale-factor=2", "--window-size=1080,1440", "--hide-scrollbars",
        f"--screenshot={dst}", f"file://{src}"], capture_output=True, timeout=120)
    ok = os.path.exists(dst)
    print(f"card{i:02d}: {'OK' if ok else 'FAIL'} {os.path.getsize(dst) if ok else r.stderr.decode()[-150:]}")