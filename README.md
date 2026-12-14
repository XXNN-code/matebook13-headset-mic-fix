# MateBook 13 耳机麦克风修复（Deepin / Linux）

华为 MateBook 13 (WRTB-WXX9) 的 ALC256 声卡在 Linux 下默认不暴露耳机麦克风：BIOS 把引脚 `0x19` 标成 `[N/A]`，内核不建输入端口。

## 修复

```bash
sudo bash fix-headset-mic.sh          # 自动轮换方案
sudo bash fix-headset-mic.sh quick    # 直接上首选方案 + 录音验证
sudo bash fix-headset-mic.sh hwtest   # ALSA 直采判真假信号
sudo bash fix-headset-mic.sh persist  # 固化（gain + 开机恢复）
sudo bash fix-headset-mic.sh revert   # 全部还原
```

生效方案：`options snd-hda-intel model=alc255-acer,dell-headset-multi`（`/etc/modprobe.d/alc256-headset-mic.conf`）。

## 两个坑

1. **增益饱和**：端口出现后 WirePlumber 会把 `Capture` 拉回 100%（30dB），叠 Boost 后 ~70% 样本削顶，表现为满刻度噪声。需 `Capture 70%` + `alsactl store`。
2. **echo-cancel 吞声**：webrtc AEC（`digital_gain_control=1`）把耳机麦压成静音。App 录不到时把默认源直接指向 `alsa_input.pci-0000_00_1f.3.analog-stereo`。

## 相关

- Deepin issue: https://github.com/linuxdeepin/developer-center/issues/14475
- 社区补充: https://github.com/nekr0z/linux-on-huawei-matebook-13-2019/issues/43
- 参考: https://github.com/nekr0z/linux-on-huawei-matebook-13-2019

## License

MIT
