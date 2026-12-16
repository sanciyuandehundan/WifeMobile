import SwiftUI

/// 设置页与手机端声纹录入页（米白与暖可可卡片风格，就地展开录制声纹）。
struct SettingsView: View {
    @EnvironmentObject var wife: Wife
    @Environment(\.dismiss) var dismiss
    @State var scanning = false
    @State var clearing = false
    @State var enrolling = false
    @State private var clearingChat = false
    @State private var chatToClear = ""
    @State private var archivedChat: Chat? = nil

    var body: some View {
        Group {
            if enrolling { VoiceprintView { enrolling = false } } else { settings }
        }
        .preferredColorScheme(wife.appearance.scheme)
    }

    private func sense(_ title: String, _ gate: String, _ value: Binding<Bool>) -> some View {
        let allowed = wife.hostAllows(gate)
        return Toggle(isOn: value) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if !allowed { Text("电脑上暂未开启").font(.caption).foregroundStyle(P.muted) }
            }
        }
        .disabled(!allowed && !value.wrappedValue)
    }

    private var connection: some View {
        Card {
            Heading("电脑连接与省流量")
            Row(label: "配对的电脑", value: wife.computer.isEmpty ? "电脑" : wife.computer)
            Row(label: "现在", value: wife.connectionStatus)
            if let pan = wife.pcBtPanProtected {
                Row(label: "电脑热点用量保护", value: pan ? "已开启" : "未开启")
            }
            Toggle("后台保持连接", isOn: $wife.stayConnected)
            Text("锁屏后也能及时收到消息，会多用一点电。关掉后，哄睡仍会继续。")
                .font(.caption).foregroundStyle(P.muted)
            Toggle("蜂窝省流量保护", isOn: $wife.cellularDataGuard)
            Text("使用蜂窝网络或低数据模式时，暂停定时分享画面。")
                .font(.caption).foregroundStyle(P.muted)
            Divider()
            Row(label: "手机声纹", value: "\(wife.voiceprints) 段")
            Text("让她从周围的说话声里认出你。手机声纹单独存在电脑上。")
                .font(.caption).foregroundStyle(P.muted)
            HStack {
                Button("录手机声纹") { enrolling = true }.foregroundStyle(P.accent)
                Spacer()
                if wife.voiceprints > 0 {
                    Button("清掉声纹") { clearing = true }.foregroundStyle(P.danger)
                }
            }
            .disabled(wife.enrollingBusy || !wife.connected || wife.awake != true)
            if !wife.enrolling.isEmpty {
                Text(wife.enrolling).font(.caption).foregroundStyle(wife.enrollFailed ? P.danger : P.muted)
            }
        }
    }

    private var records: some View {
        Card {
            Button("重新配对") { scanning = true }.foregroundStyle(P.accent)
            if wife.chat.hasArchive {
                Button("查看以前的聊天") { archivedChat = wife.chat.store(for: "legacy") }.foregroundStyle(P.accent)
            }
            Button("清空当前聊天记录", role: .destructive) {
                chatToClear = wife.chat.key
                clearingChat = true
            }
            .foregroundStyle(P.danger)
            .disabled(wife.items.isEmpty)
            .confirmationDialog("清空当前聊天记录？", isPresented: $clearingChat, titleVisibility: .visible) {
                Button("清空", role: .destructive) { wife.clearChat(key: chatToClear) }
            } message: {
                Text("只删除这部手机上和她的消息、语音和照片，无法撤销。")
            }
        }
    }

    private var settings: some View {
        VStack(spacing: 0) {
            TopBar(title: "偏好", done: { dismiss() })
            ScrollView {
                VStack(spacing: 14) {
                    Card {
                        Heading("陪伴与外观")
                        Picker("外观", selection: $wife.appearance) {
                            ForEach(AppearanceMode.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        Toggle("她总是用语音回", isOn: $wife.voiceReplies)
                        Toggle("收到语音自动播放", isOn: $wife.autoPlayVoice)
                    }
                    ListeningCards(relay: wife.computerAudio)
                    Card {
                        Heading("随身感知与回应")
                        sense("让她看看眼前的画面", "camera", $wife.cameraEnabled)
                        sense("轻轻震动回应你", "haptics", $wife.hapticsEnabled)
                        sense("感受你的心跳起伏", "heart_rate", $wife.heartRateEnabled)
                        sense("了解你的作息与步数", "health_sleep", $wife.healthSleepEnabled)
                        sense("感知你的动静与点头", "motion_activity", $wife.motionActivityEnabled)
                        sense("充电休息时安静不打扰", "device_state", $wife.deviceStateEnabled)
                    }
                    connection
                    records
                }
                .font(.subheadline).foregroundStyle(P.text).tint(P.accent).padding(16)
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
                Text("按住按钮，用平常的声音读一句，读完松手。")
                    .font(.system(size: 14)).foregroundStyle(P.muted)
                if index < Self.sentences.count {
                    Card {
                        Text("第 \(index + 1) 句，共 \(Self.sentences.count) 句").font(.system(size: 13)).foregroundStyle(P.muted)
                        Text(Self.sentences[index]).font(.system(size: 22, weight: .semibold)).foregroundStyle(P.text)
                    }
                    HoldToTalk(recorder: recorder, title: wife.enrollingBusy ? "等电脑确认…" : "按住 读这句", shortest: 1500,
                               sent: { recording, _ in wife.enroll(recording) },
                               failed: { wife.enrolling = $0 })
                    .disabled(!wife.connected || wife.awake != true || wife.sleeping || wife.enrollingBusy)
                } else {
                    Card {
                        Text("这一组录好了。以后手机传来的声音，电脑都会核对是不是你。").font(.system(size: 17)).foregroundStyle(P.text)
                        Button("再录一组") {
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
            if !wife.enrollingBusy { wife.enrolling = "" }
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
