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
- **每次功能改动都要升版本号**（`control` 里 `Version:` + `Sources/JGPTAboutVC.m` 的 `kAboutVersion` + `Sources/JGPTSettingsVC.m` 的"版本 X.Y.Z"文案 + `Sources/JGPTWeChat.m` 插件注册处的版本号，四处保持一致），再 `make package`。
  原因：手机上按版本号判断要不要重装，版本号不变（比如一直是 2.7.6）时 Sileo/dpkg 会当"已是最新"直接跳过，实际跑的还是旧二进制，表现为"重新装了但没生效"。
  一键做法：`./bump-version.sh`（默认 patch+1，`./bump-version.sh minor` / `./bump-version.sh major` 可升大版本），改完记得重新编译打包。
