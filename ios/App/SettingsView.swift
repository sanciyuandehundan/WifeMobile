import SwiftUI

/// 设置页与手机端声纹录入页（米白与暖可可卡片风格，就地展开录制声纹）。
struct SettingsView: View {
    @EnvironmentObject var wife: Wife
    @ObservedObject private var relay = Wife.shared.computerAudio
    @Environment(\.dismiss) var dismiss
    @State var scanning = false
    @State var clearing = false
    @State var enrolling = false
    @State private var clearingChat = false
    @State private var chatToClear = ""
    @State private var archivedChat: Chat? = nil

    var body: some View {
        if enrolling {
            VoiceprintView { enrolling = false }
        } else {
            settings
        }
    }

    var settings: some View {
        VStack(spacing: 0) {
            TopBar(title: "设置", done: { dismiss() })
            ScrollView {
                VStack(spacing: 14) {
                    Card {
                        Heading("她怎么回")
                        Toggle(isOn: $wife.voiceReplies) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("她总是用语音回").font(.system(size: 15)).foregroundStyle(P.text)
                                Text("打字时也能听见她。哄睡时，她会自动放轻声音。")
                                    .font(.system(size: 12)).foregroundStyle(P.muted)
                            }
                        }
                        .tint(P.accent)
                        Toggle(isOn: $wife.autoPlayVoice) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("收到语音自动播放").font(.system(size: 15)).foregroundStyle(P.text)
                                Text("收到她发来的语音消息时自动播放。正在通话、哄睡或音频中转实时播放她时不会重复叠播。")
                                    .font(.system(size: 12)).foregroundStyle(P.muted)
                            }
                        }
                        .tint(P.accent)
                    }
                    Card {
                        Heading("感官与互动")
                        Toggle(isOn: $wife.cameraEnabled) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("摄像头抽帧").font(.system(size: 15)).foregroundStyle(P.text)
                                Text("仅在前台或通话时低频抽帧给她看，画面只在内存里直传，不保存到手机。")
                                    .font(.system(size: 12)).foregroundStyle(P.muted)
                            }
                        }
                        .tint(P.accent)
                        Toggle(isOn: $wife.hapticsEnabled) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("细腻触觉震动").font(.system(size: 15)).foregroundStyle(P.text)
                                Text("让她能通过轻抚、心跳或轻拍的震动回应你。")
                                    .font(.system(size: 12)).foregroundStyle(P.muted)
                            }
                        }
                        .tint(P.accent)
                        Toggle(isOn: $wife.heartRateEnabled) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("耳机心率").font(.system(size: 15)).foregroundStyle(P.text)
                                Text("通过 HealthKit 读取 AirPods Pro 3 或蓝牙心率设备；结束时自动丢弃会话，不写入健身记录。")
                                    .font(.system(size: 12)).foregroundStyle(P.muted)
                            }
                        }
                        .tint(P.accent)
                        Toggle(isOn: $wife.healthSleepEnabled) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("健康与睡眠作息").font(.system(size: 15)).foregroundStyle(P.text)
                                Text("解锁态只读 iPhone 睡眠作息、步数与锻炼记录，以及 AirPods Pro 3 耳机音量护耳。")
                                    .font(.system(size: 12)).foregroundStyle(P.muted)
                            }
                        }
                        .tint(P.accent)
                        Toggle(isOn: $wife.motionActivityEnabled) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("出行与头部动作").font(.system(size: 15)).foregroundStyle(P.text)
                                Text("零定位权限感知步行与通勤状态，并在佩戴耳机时识别点头、摇头及持续低头或躺卧姿态。")
                                    .font(.system(size: 12)).foregroundStyle(P.muted)
                            }
                        }
                        .tint(P.accent)
                        Toggle(isOn: $wife.deviceStateEnabled) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("设备状态与防打扰").font(.system(size: 15)).foregroundStyle(P.text)
                                Text("感知低电量、充电/锁屏、专注模式，以及深夜充电锁屏自动静默不打扰。")
                                    .font(.system(size: 12)).foregroundStyle(P.muted)
                            }
                        }
                        .tint(P.accent)
                    }
                    Card {
                        Heading("电脑与流量")
                        Row(label: "配对的电脑", value: wife.computer.isEmpty ? "电脑" : wife.computer)
                        Row(label: "现在", value: wife.connectionStatus)
                        if let activity = relay.activity { Row(label: "电脑音频", value: activity) }
                        if let pan = wife.pcBtPanProtected {
                            Row(label: "电脑蓝牙热点防偷流", value: pan ? "已开启（仅直连不走外网）" : "未开启")
                        }
                        Toggle(isOn: $wife.cellularDataGuard) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("蜂窝与热点省流量保护").font(.system(size: 15)).foregroundStyle(P.text)
                                Text("在 4G/5G 蜂窝网络或系统低数据模式下自动暂停周期性画面抽帧，防止后台偷跑手机流量。")
                                    .font(.system(size: 12)).foregroundStyle(P.muted)
                            }
                        }
                        .tint(P.accent)
                        Button("重新配对") { scanning = true }
                            .font(.system(size: 15, weight: .semibold)).foregroundStyle(P.accent).padding(.top, 2)
                    }
                    Card {
                        Heading("聊天记录")
                        Button("清空当前聊天记录", role: .destructive) {
                            chatToClear = wife.chat.key
                            clearingChat = true
                        }
                        .foregroundStyle(P.danger)
                        .disabled(wife.items.isEmpty)
                        .confirmationDialog("清空当前聊天记录？", isPresented: $clearingChat, titleVisibility: .visible) {
                            Button("清空", role: .destructive) { wife.clearChat(key: chatToClear) }
                        } message: {
                            Text("只会删除这部手机上当前角色的消息、语音和照片，无法撤销。")
                        }
                        if wife.chat.hasArchive {
                            Button("查看旧版聊天记录") { archivedChat = wife.chat.store(for: "legacy") }.foregroundStyle(P.accent)
                        }
                    }
                    Card {
                        Heading("声纹")
                        Text("录过以后，手机传来的声音（通话、语音消息）要对得上你的声纹，她才当成是你说的。还没录时，配对过的手机就算你。")
                            .font(.system(size: 13)).foregroundStyle(P.muted)
                        Row(label: "已经录了", value: "\(wife.voiceprints) 段")
                        HStack(spacing: 18) {
                            Button("录手机声纹") { enrolling = true }.buttonStyle(.borderedProminent).tint(P.accent)
                            if wife.voiceprints > 0 {
                                Button("清掉手机声纹") { clearing = true }.font(.system(size: 15)).foregroundStyle(P.danger)
                            }
                        }
                        .padding(.top, 2)
                    }
                    Card {
                        Heading("收她的消息")
                        Toggle(isOn: $wife.stayConnected) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("在后台一直连着").font(.system(size: 15)).foregroundStyle(P.text)
                                Text("锁屏或离开电脑后自动保持连接收她的消息，会多用一点电。哄睡播放不受这个开关影响。")
                                    .font(.system(size: 12)).foregroundStyle(P.muted)
                            }
                        }
                        .tint(P.accent)
                        Text("关闭后，打开 Wife 就能看到她留给你的消息。")
                            .font(.system(size: 12)).foregroundStyle(P.muted)
                    }
                }
                .padding(16)
            }
        }
        .background(P.window.ignoresSafeArea())
        .confirmationDialog("清掉手机上录的声纹？", isPresented: $clearing, titleVisibility: .visible) {
            Button("清掉", role: .destructive) { wife.clearVoiceprint() }
        }
        .sheet(isPresented: Binding(get: { archivedChat != nil }, set: { if !$0 { archivedChat = nil } })) {
            if let archivedChat { ArchivedChatView(chat: archivedChat) }
        }
        .sheet(isPresented: $scanning) {
            ScanSheet {
                scanning = false
                dismiss()
            }
        }
    }
}

private struct ArchivedChatView: View {
    @EnvironmentObject var wife: Wife
    @Environment(\.dismiss) var dismiss
    @ObservedObject var player = Wife.shared.player
    @State var looking: Item? = nil
    let chat: Chat

    var body: some View {
        VStack(spacing: 0) {
            TopBar(title: "旧版聊天记录", done: { dismiss() })
            Text("旧版没有记录消息属于哪个角色，所以单独存放。")
                .font(.footnote).foregroundStyle(P.muted).padding(12)
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(chat.items) { item in
                        Bubble(item: item, chat: chat, playing: player.playing == item.id,
                               play: { wife.play(item, from: chat) }, look: { looking = item })
                    }
                }
                .padding(12)
            }
        }
        .background(P.window.ignoresSafeArea())
        .fullScreenCover(item: $looking) { item in PhotoView(image: chat.picture(item.id)) }
    }
}

/// 手机端声纹采集界面：等电脑确认写入 eres2netv2-phone 成功后再推进下一句，报错时留在当前句方便重读，并支持继续补录提升防误触率。
struct VoiceprintView: View {
    static let sentences = ["我回来了，今天过得怎么样？", "等我一下，我先去倒杯水。", "今天天气不错，我们出去走走吧。",
                            "晚上想吃点什么？我来做饭。", "这首歌真好听，再放一遍吧。"]

    @EnvironmentObject var wife: Wife
    @StateObject var recorder = Recorder(voiceprint: true)
    @State var index = 0
    let back: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            TopBar(title: "录手机声纹", back: back)
            VStack(alignment: .leading, spacing: 16) {
                Text("用平常说话的声音读下面这句：按住按钮读，读完松开。一共 \(Self.sentences.count) 句，电脑会把手机里你的声纹单独记下来防误触。")
                    .font(.system(size: 14)).foregroundStyle(P.muted)
                if index < Self.sentences.count {
                    Card {
                        Text("第 \(index + 1) 句，共 \(Self.sentences.count) 句").font(.system(size: 13)).foregroundStyle(P.muted)
                        Text(Self.sentences[index]).font(.system(size: 22, weight: .semibold)).foregroundStyle(P.text)
                    }
                    HoldToTalk(recorder: recorder, title: wife.enrollingBusy ? "正在上传核验…" : "按住 读这句", shortest: 1500,
                               sent: { recording, _ in wife.enroll(recording) },
                               failed: { wife.enrolling = $0 })
                    .disabled(!wife.connected || wife.sleeping || wife.enrollingBusy)
                } else {
                    Card {
                        Text("这一组录好了。以后手机传来的声音，电脑都会核对是不是你。").font(.system(size: 17)).foregroundStyle(P.text)
                        Button("再录一组（多录几句更准）") {
                            wife.enrolling = ""
                            index = 0
                        }
                        .font(.system(size: 15, weight: .semibold)).foregroundStyle(P.accent).padding(.top, 4)
                    }
                }
                Text(wife.connected && !wife.enrolling.isEmpty ? wife.enrolling : wife.connectionStatus)
                    .font(.system(size: 13)).foregroundStyle(wife.enrollFailed ? P.danger : P.muted)
                Text("电脑上已经有 \(wife.voiceprints) 段手机声纹").font(.system(size: 12)).foregroundStyle(P.muted)
                Spacer()
            }
            .padding(20)
        }
        .background(P.window.ignoresSafeArea())
        .overlay { if recorder.recording { RecordingBadge(recorder: recorder) } }
        .onAppear {
            wife.enrolling = ""
            wife.enrollingBusy = false
        }
        .onChange(of: wife.enrollConfirmed) { _ in
            if index < Self.sentences.count { index += 1 }
        }
    }
}

struct TopBar: View {
    let title: String
    var back: (() -> Void)?
    var done: (() -> Void)?

    var body: some View {
        ZStack {
            Text(title).font(.system(size: 17, weight: .bold)).foregroundStyle(P.text)
            HStack {
                if let back {
                    Button(action: back) {
                        HStack(spacing: 3) {
                            Image(systemName: "chevron.left").font(.system(size: 15, weight: .semibold))
                            Text("返回").font(.system(size: 16))
                        }
                    }
                    .foregroundStyle(P.accent)
                }
                Spacer()
                if let done {
                    Button("好", action: done).font(.system(size: 16, weight: .semibold)).foregroundStyle(P.accent)
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
        .overlay(alignment: .bottom) { Rectangle().fill(P.border).frame(height: 0.5) }
    }
}

struct Card<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) { content }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(P.surface)
            .clipShape(RoundedRectangle(cornerRadius: 18))
    }
}

struct Heading: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View { Text(text).font(.system(size: 17, weight: .bold)).foregroundStyle(P.text) }
}

struct Row: View {
    let label: String
    let value: String

    var body: some View {
        HStack {
            Text(label).font(.system(size: 15)).foregroundStyle(P.text)
            Spacer()
            Text(value).font(.system(size: 15)).foregroundStyle(P.muted)
        }
    }
}
