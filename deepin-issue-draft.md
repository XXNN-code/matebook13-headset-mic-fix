# Issue 草稿（贴到 https://github.com/linuxdeepin/developer-center/issues）

标题：
```
25 —— MateBook 13 (WRTB-WXX9) 3.5mm 耳机麦克风默认不可用，需手动指定 HDA model 参数
```

## 软件版本

- Deepin 25，内核 6.18
- 声卡：Realtek ALC256，PCI SSID `1e83:3e1a`（不在内核 quirk 表中，表内华为条目仅 19e5:3204/320f/3212）
- BIOS 1.26 (2022-11-18)；Windows 同机耳机麦正常，硬件通路完好

## 复现步骤

1. MateBook 13 插入 4 段（TRRS）耳机
2. 声音设置 → 输入：只有"内部话筒"，无"头挂麦克风"
3. `pactl list cards` 确认输入端口仅 `analog-input-internal-mic`

## 现象

- 耳机输出正常（`analog-output-headphones` available），耳机麦无任何输入端口
- codec 引脚 `0x19` 的 BIOS 默认配置为 `0x411111f0 [N/A]`（未接线），驱动因此跳过建端口
- 同型机社区已知解（openSUSE bug 1149040，ALSA 维护者建议）：`model=alc255-acer,dell-headset-multi`

## 期望结果

默认即可用耳机麦克风。

## 验证过的修复

`/etc/modprobe.d/` 写入：
```
options snd-hda-intel model=alc255-acer,dell-headset-multi
```
重载后 `analog-input-headset-mic` 端口出现，录音实测正常（削顶 8%）。

**附带发现**：该机型 BIOS 未暴露增益默认值，PipeWire/WirePlumber 路由后 `Capture` 控件会回到 100%（30dB），配合 Boost 易致输入满刻度饱和（实测 69% 样本削顶、听感为噪声）。建议发行版层面为该机型随 model 参数一同恢复合理采集增益（`Capture 70%` 左右），或 `alsactl store` 保存状态开机恢复。

## 建议的根本修复（内核侧）

在 `sound/pci/hda/patch_realtek.c` quirk 表加一条（等效于上述 model 参数）：
```c
SND_PCI_QUIRK(0x1e83, 0x3e1a, "Huawei MateBook 13", ALC269_FIXUP_DELL1_MIC_NO_PRESENCE),
```
或按上游惯例发补丁到 alsa-devel 邮件列表（抄送 tiwai@suse.de）。

## 参考

- openSUSE bug 1149040（同机型同 codec，维护者建议 dell-headset-multi）
- https://github.com/nekr0z/linux-on-huawei-matebook-13-2019 （Soundcard 章节，model=alc255-acer,dell-headset-multi）
