# 本地编译（macOS + theos）

## 环境

- `THEOS=~/theos`（含 vendor 子模块 + `bin/dm.pl`）
- iOS SDK：`~/theos/sdks/iPhoneOS14.5.sdk`

## 编译

```bash
cd <repo>
export THEOS=$HOME/theos
make clean && make package ROOTLESS=1
```

产物：`packages/com.wechatai.analysis_<版本>_iphoneos-arm64.deb`

拷到桌面方便拿取：

```bash
cp -f packages/com.wechatai.analysis_*_iphoneos-arm64.deb ~/Desktop/
```

## 安装（手机上，SSH）

```bash
sudo dpkg -i ~/Downloads/com.wechatai.analysis_*.deb
sudo killall -9 WeChat
```

环境：Dopamine rootless / Sileo / WeChat 8.0.80 / iPhone 8 Plus iOS 16.3。

## 注意

- 编译开 `-Werror`，严格。
- 改动涉及卡片高度（`JGPTInlineCard.m`）时，行高（`XMRowHeightTrampoline`）与卡片布局必须共用 `XMAllocatedCardHeight`，否则展开/收起那帧会错位。
