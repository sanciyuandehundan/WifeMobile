# WifeMobile

在 iPhone 上延续和电脑上同一个她的对话。角色、记忆、主力大脑 Qwen4、看图、听写和发声都在纯 Rust 宿主 WifeBody。手机和桌面共享人格，分别描述各自的在场与空间。iPhone 和 Android 都只做远程客户端，断线后保留待送消息，永不在手机跑模型。

## 第一次见面

1. 启动电脑上的 WifeBody 和「手机」。手机和电脑先连同一无线网络，电脑上点「显示配对码」，手机扫码。二维码只能用一次，五分钟或关窗后失效。
2. 聊天页可以打字、按住说话、拍照、选照片、听语音和打开她分享的视频。电话按钮进入实时通话，可切换在电脑旁、哄睡、静音和外放。通话时她说完，字幕再留两秒。
3. 在「偏好」里选跟随系统、奶油日间或烛光夜间，调整语音回复和自动播放。iOS 26 的抬头按钮、聊天悬浮坞、通话控制使用系统 Liquid Glass。开启「降低透明度」或使用 iOS 16–25 时显示不透明暖色表面。电脑窗口始终不透明。
4. 手机声纹在电脑上单独保存。按住读一句，等电脑确认后再读下一句。每组五句，可继续补录。清空聊天只影响本机当前角色的记录，清掉声纹需单独确认。

## 戴上耳机

以 iPhone + AirPods Pro 3 为基准，无需 Apple Watch。先在电脑「手机」窗口选播放设备，再点聊天页的耳机图标。可以切换坐姿和躺姿、对齐房间正前方，分别调电脑媒体、她的声音和哄睡音量。电脑媒体是镜像，原设备仍可能出声。摘掉耳机后中转暂停，不自动转到手机外放。通话前先关掉耳机中转。

无墙双耳声场固定 `reverb=0.0`。真实拟音由宿主混入音频，缺素材时保持安静，手机不合成白噪声。已定位的立体声直接混音，带定位剧本的单声道随头部方向移动，支持 `cup_ear` 近耳共鸣。实际音量仍取决于耳机与系统设置。

## 连接与隐私

- 电脑桥 `pc/` 通过同级 AddonSDKWife 的 `wife-mobile` 客户端连接 `ws://127.0.0.1:18765/v1/addon`。手机使用 [WifeLink](protocol.md)，聊天与耳机中转优先走数据线，其次无线，最后低功耗蓝牙。实时电话需要无线 UDP 会话。
- 在家直连，外出需要可达的公网地址与 UDP 18766。可选在家更新地址、借助公共 DHT 查找加密地址或重新扫码。不使用第三方 STUN、媒体服务器或推送服务。DHT 节点参与地址查找，不转发聊天和声音。
- 电脑热点用量保护控制电脑能否借蓝牙热点上网。手机省流量保护会在蜂窝或低数据模式下暂停周期画面，专用数据线除外。公网音频还受电脑和宿主策略限制。
- iPhone 的画面、触觉、心率、作息、动作和设备状态均默认关闭，只有手机与宿主都允许才启用。开启触觉后可长按头像 0.45 秒摸头。照片与聊天附件由手机按角色保存，自动感知的相机画面不入相册。
- 后台保持连接默认开启，iOS 借静音音频维持连接，会增加耗电。关闭后可在回到前台或系统后台刷新时取消息。锁屏哄睡独立运行，系统来电、断网或强制退出可能中断。

## 构建与验证

### Windows 桥

将 `WifeMobile`、`WifeBody` 和 `AddonSDKWife` 放在同一目录。使用 Python 3.10 或更新版本，在 `pc/` 下执行以下命令。要运行原生音频测试，请在具备 C11 编译器的开发者终端执行。

```powershell
python -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r requirements.txt
.\.venv\Scripts\python.exe -m pytest
.\.venv\Scripts\python.exe main.py --settings
```

桥使用 SoundCard 的 WASAPI 播放回环。`pc/data/` 包含设备登记、设置和待送消息，禁止提交。

### iPhone

`ios/App` 是 SwiftUI 界面与设备服务，`ios/WifeLink` 包含协议、空间定位及 C 音频环。使用 Xcode 26 和 XcodeGen。项目最低支持 iOS 16。[构建流程](.github/workflows/ios.yml) 在 `macos-26` 上执行 `swift test`、原生音频测试、生成工程和 Release 构建，产物 `Wife-unsigned.ipa` 需签名后安装。

### Android

`android/` 提供远程聊天和通话。使用 JDK 21、SDK 37、Build Tools 36.1.0、NDK 29.0.14206865 和 CMake 3.31.6。配置 `android/local.properties` 中的 `sdk.dir`，把 libopus 1.5.2 源码放到 `android/third_party/opus/`，在 `android/` 下执行 `.\gradlew.bat :app:testDebugUnitTest :app:assembleDebug`。两端协议测试共用 `pc/tests/vectors.json`。

[AGPL-3.0-only](LICENSE) · [iOS 第三方许可](ios/App/THIRD_PARTY_NOTICES.txt) · [Android 第三方许可](android/app/src/main/assets/THIRD_PARTY_NOTICES.txt)
