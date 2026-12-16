import SwiftUI
import WifeLink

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
            Heading("电脑连接")
            Row(label: "配对的电脑", value: wife.computer.isEmpty ? "电脑" : wife.computer)
            Row(label: "现在", value: wife.connectionStatus)
            if let via = wife.connectionVia { Row(label: "连接方式", value: via) }
            if wife.connected, let ms = wife.rttMs { Row(label: "连接延迟", value: "\(ms) ms") }
            Toggle("后台保持连接", isOn: $wife.stayConnected)
            Text("锁屏后也能及时收到消息，会多用一点电。关掉后，哄睡仍会继续。")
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
                    Card {
                        Toggle("热点防电脑偷跑流量", isOn: Binding(get: { wife.pcBtPanProtected == true }, set: wife.setPanProtection))
                            .disabled(!wife.connected || wife.pcBtPanProtected == nil)
                        Text(wife.pcBtPanProtected == nil ? "连接电脑的蓝牙或 USB 个人热点后可用。" : "切换时请在电脑确认管理员提示。开启后只直连手机传声音和消息，不借手机流量上外网。普通 Wi-Fi 热点不在保护范围。")
                            .font(.caption).foregroundStyle(P.muted)
                    }
                    AddressSettings()
                    Card {
                        Heading("近处与远处怎么连接")
                        Text("近处 · 在家或电脑旁").bold()
                        Text("① 同一 Wi-Fi 自动直连。\n② 插 USB 数据线，音频无损、延迟最低。\n③ 开个人热点让电脑用蓝牙或 USB 连接，建议先在电脑开启「防电脑通过手机热点偷跑流量」。")
                        Text("远处 · 出门在外").bold()
                        Text("直拨家里电脑的公网 IPv6 或映射的 IPv4。宽带重拨换了 IP，就用自己的邮箱找回一次，或把地址暗号、二维码发给自己，粘贴或扫码即连。确认后全程端到端直连，无第三方中转。")
                    }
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

private struct AddressSettings: View {
    @EnvironmentObject var wife: Wife
    @State private var scanning = false
    @State private var host = ""
    @State private var port = "993"
    @State private var user = ""
    @State private var password = ""

    private func load(_ config: MailConfig?) {
        host = config?.host ?? ""
        port = String(config?.port ?? 993)
        user = config?.user ?? ""
        password = config?.password ?? ""
    }

    private func serverField(_ value: Binding<String>) -> Binding<String> {
        Binding(get: { value.wrappedValue }, set: { input in
            if value.wrappedValue != input { password = "" }
            value.wrappedValue = input
        })
    }

    private var config: MailConfig? {
        MailConfig(fields: ["host": host, "port": port, "user": user, "password": password])
    }

    var body: some View {
        Card {
            Heading("外出抗换 IP（自己的邮箱暗号）")
            Text("先在电脑选「自己的邮箱暗号」。旧地址拨不通时，手机只读一次加密草稿。可由电脑同步配置，也可手填。")
                .font(.caption).foregroundStyle(P.muted)
            Group {
                TextField("IMAP 主机", text: serverField($host)).keyboardType(.URL)
                TextField("TLS 端口", text: serverField($port)).keyboardType(.numberPad)
                TextField("邮箱地址", text: $user).keyboardType(.emailAddress)
                SecureField("应用专用密码", text: $password)
            }
            .textInputAutocapitalization(.never).autocorrectionDisabled().textFieldStyle(.roundedBorder)
            HStack {
                Button("保存到钥匙串") { if let config { wife.saveMail(config) } }.disabled(config == nil)
                Spacer()
                Button("清除本机配置", role: .destructive) { wife.saveMail(nil); load(nil) }
            }
            Button(wife.checkingMail ? "正在查找…" : "立即查一次新地址") {
                if let config, config != wife.mailConfig { wife.saveMail(config) }
                wife.checkMail()
            }.disabled(config == nil || wife.checkingMail)
            Divider()
            Text("不用邮箱也可以。把电脑生成的加密暗号发给自己，已有配对会保留。").font(.caption).foregroundStyle(P.muted)
            HStack {
                Button("粘贴地址暗号") { wife.applyHereURI(UIPasteboard.general.string ?? "") }
                Spacer()
                Button("扫地址二维码") { scanning = true }
            }
            if !wife.addressNote.isEmpty { Text(wife.addressNote).font(.caption).foregroundStyle(P.muted) }
        }
        .onAppear { load(wife.mailConfig) }
        .onChange(of: wife.mailConfig) { load($0) }
        .sheet(isPresented: $scanning) { ScanSheet(addressOnly: true) { scanning = false } }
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
