import AVFoundation
import PhotosUI
import SwiftUI

/// Talking with her: words, voice messages and photos in one conversation, as in a messaging app; calling her is a
/// button at the top.
struct ChatView: View {
    @EnvironmentObject var wife: Wife
    @ObservedObject var player = Wife.shared.player
    @ObservedObject private var relay = Wife.shared.computerAudio
    @StateObject var recorder = Recorder()
    @State var typed = ""
    @State var speaking = false                 // the hold-to-talk button in place of the keyboard
    @State var camera = false
    @State var picked: PhotosPickerItem?
    @State var settings = false
    @State var computerAudio = false
    @State var looking: Item?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var status: String {
        if let activity = relay.activity { return activity }
        guard let via = wife.connectionVia else { return wife.connectionStatus }
        if wife.sleeping { return via + " · 哄睡中" }
        if wife.awake == false { return via + " · 她在休息" }
        if !wife.typing.isEmpty { return via + " · 正在回复" }
        return via + "连着"
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            conversation
                .fullScreenCover(item: $looking) { item in PhotoView(image: wife.chat.picture(item.id)) }
                .safeAreaInset(edge: .bottom, spacing: 0) { dock }
                .fullScreenCover(isPresented: $camera) { Camera { wife.sendPhoto($0) }.ignoresSafeArea() }
        }
        .background(P.window.ignoresSafeArea())
        .overlay { if recorder.recording { RecordingBadge(recorder: recorder) } }
        .onChange(of: recorder.recording) { wife.recordingBedtime($0) }
        .sheet(isPresented: $settings) { SettingsView() }
        .sheet(isPresented: $computerAudio) { ComputerAudioView(relay: relay) }
        .fullScreenCover(isPresented: Binding(get: { wife.inCall }, set: { _ in })) { CallView() }
        .onChange(of: picked) { item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                    await MainActor.run { wife.sendPhoto(image) }
                }
                await MainActor.run { picked = nil }
            }
        }
    }

    var header: some View {
        HStack(spacing: 12) {
            Avatar(name: wife.her, image: wife.avatar)
                .onLongPressGesture(minimumDuration: 0.45) {
                    wife.sendTouch("pet", intensity: 0.7, durationMs: 500)
                }
            VStack(alignment: .leading, spacing: 1) {
                Text(wife.her).font(.system(size: 17, weight: .bold)).foregroundStyle(P.text)
                Label(status, systemImage: wife.sleeping ? "moon.fill" : "circle.fill")
                    .font(.footnote).foregroundStyle(wife.sleeping ? P.nightLight : P.muted)
                    .lineLimit(1).minimumScaleFactor(0.85)
            }
            Spacer()
            Button { computerAudio = true } label: {
                Image(systemName: "headphones").font(.system(size: 19))
                    .foregroundStyle(relay.enabled ? P.accent : P.muted).frame(width: 44, height: 44)
            }
            .accessibilityLabel("电脑音频中转")
            Button(action: wife.call) {
                Image(systemName: "phone.fill").font(.system(size: 17)).foregroundStyle(P.accent)
                    .frame(width: 44, height: 44).background(P.soft).clipShape(Circle())
            }
            .accessibilityLabel("通话")
            Button { settings = true } label: {
                Image(systemName: "gearshape").font(.system(size: 18)).foregroundStyle(P.muted).frame(width: 44, height: 44)
            }
            .accessibilityLabel("设置")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) { Rectangle().fill(P.border).frame(height: 0.5) }
    }

    var conversation: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(Array(wife.items.enumerated()), id: \.element.id) { index, item in
                        if index == 0 || item.t - wife.items[index - 1].t > 5 * 60_000 { TimeLine(date: item.date) }
                        Bubble(item: item, chat: wife.chat, playing: player.playing == item.id,
                               play: { wife.play(item) }, look: { looking = item })
                    }
                    if !wife.typing.isEmpty { Bubble.her(Text(wife.typing + " …").foregroundStyle(P.muted)) }
                    if !wife.note.isEmpty {
                        Text(wife.note).font(.system(size: 12)).foregroundStyle(P.muted).multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(12)
            }
            .scrollDismissesKeyboard(.interactively)
            .onAppear { reader.scrollTo("end", anchor: .bottom) }
            .onChange(of: wife.items.count) { _ in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { reader.scrollTo("end", anchor: .bottom) }
            }
            .onChange(of: wife.typing) { _ in reader.scrollTo("end", anchor: .bottom) }
        }
    }

    @ViewBuilder var dock: some View {
        if #available(iOS 26.0, *), !reduceTransparency {
            GlassEffectContainer(spacing: 4) {
                VStack(spacing: 8) {
                    quickActions.glassEffect(.regular, in: Capsule())
                    bar.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 25))
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
            }
        } else {
            VStack(spacing: 8) {
                quickActions.background(P.surface, in: Capsule()).overlay(Capsule().strokeBorder(P.border))
                bar.background(P.surface, in: RoundedRectangle(cornerRadius: 25))
                    .overlay(RoundedRectangle(cornerRadius: 25).strokeBorder(P.border))
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
        }
    }

    var quickActions: some View {
        HStack(spacing: 2) {
            quick(speaking ? "打字" : "说话", speaking ? "keyboard" : "mic", speaking) { speaking.toggle() }
            quick(wife.sleeping ? "停下哄睡" : "哄睡", wife.sleeping ? "moon.fill" : "moon", wife.sleeping) {
                wife.toggleSleep()
            }
            quick(wife.muted ? "打开声音" : "静音", wife.muted ? "speaker.slash.fill" : "speaker.wave.2", wife.muted) {
                wife.muted.toggle()
            }
        }
        .padding(4)
    }

    func quick(_ title: String, _ icon: String, _ selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.footnote.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(selected ? P.nightLight : P.text)
                .background(selected ? P.soft : Color.clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    var bar: some View {
        HStack(spacing: 4) {
            if speaking {
                HoldToTalk(recorder: recorder, title: "按住 说话", sent: { wife.sendVoice($0, ms: $1) },
                           failed: { wife.note = $0 })
            } else {
                TextField("和她说说话", text: $typed)
                    .padding(.horizontal, 12).frame(minHeight: 44)
                    .submitLabel(.send)
                    .onSubmit(send)
            }
            if !speaking, !typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button(action: send) {
                    Image(systemName: "arrow.up").font(.system(size: 16, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 44, height: 44).background(P.soft).clipShape(Circle())
                }
                .accessibilityLabel("发送")
            } else if !speaking {
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button { camera = true } label: {
                        Image(systemName: "camera").font(.system(size: 19)).foregroundStyle(P.muted).frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("拍照")
                }
                PhotosPicker(selection: $picked, matching: .images) {
                    Image(systemName: "photo").font(.system(size: 19)).foregroundStyle(P.muted).frame(width: 44, height: 44)
                }
                .accessibilityLabel("选照片")
            }
        }
        .padding(5)
    }

    func send() {
        wife.type(typed)
        typed = ""
    }
}

private struct ComputerAudioView: View {
    @EnvironmentObject var wife: Wife
    @Environment(\.dismiss) var dismiss
    @ObservedObject var relay: ComputerAudio

    var body: some View {
        VStack(spacing: 0) {
            TopBar(title: "电脑音频", done: { dismiss() })
            ScrollView {
                VStack(spacing: 14) {
                    Card {
                        Toggle("转到 AirPods", isOn: Binding(get: { relay.enabled }, set: wife.setComputerAudio))
                            .tint(P.accent).disabled(wife.inCall || !wife.paired)
                        Row(label: "电脑连接", value: wife.connectionStatus)
                        if let pan = wife.pcBtPanProtected {
                            Row(label: "蓝牙热点防偷流", value: pan ? "已开启" : "未开启")
                        }
                        Text(relay.activity ?? relay.status).font(.footnote).foregroundStyle(P.muted)
                        Text("电脑上选好要转发的播放设备。支持 USB、局域网/蓝牙热点无线和低功耗蓝牙，优先走插线与高速无线。")
                            .font(.footnote).foregroundStyle(P.muted)
                    }
                    Card {
                        Heading("她在身边")
                        Picker("位置", selection: $relay.profile) {
                            ForEach(HeadPose.Profile.allCases, id: \.self) { Text($0.displayName).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        Text(relay.tracking
                             ? (relay.roomAnchored ? "已按手机地磁锚定现实房间方向" : "正在跟随头部方向（建议先锚定房间正前方）")
                             : "头部方向暂不可用，保持固定定位")
                            .font(.footnote).foregroundStyle(P.muted)
                        Button("把现在的方向设为房间正前方") { relay.calibrate() }
                            .disabled(!relay.tracking).tint(P.accent)
                        if relay.roomAnchored {
                            Button("用手机对齐现实方向") { relay.alignToRoom() }
                                .disabled(!relay.tracking).tint(P.accent)
                        }
                    }
                    Card {
                        slider("电脑媒体", $relay.mediaVolume)
                        slider("她的声音", $relay.wifeVolume)
                        slider("哄睡", $relay.bedVolume)
                        Button(relay.settling ? "停下哄睡" : "开始哄睡") { relay.sleep() }
                            .disabled(relay.activity == nil).tint(P.accent)
                    }
                }
                .padding(16)
            }
        }
        .background(P.window.ignoresSafeArea())
        .onAppear { relay.prepareAnchorPanel() }
    }

    private func slider(_ title: String, _ volume: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).foregroundStyle(P.text)
            Slider(value: volume, in: 0...1) { Text(title) }.tint(P.accent)
        }
    }
}

/// One line of the conversation: his on the right in rose, hers on the left.
struct Bubble: View {
    let item: Item
    let chat: Chat
    let playing: Bool
    let play: () -> Void
    let look: () -> Void

    static func her<Content: View>(_ content: Content) -> some View {
        HStack {
            content.font(.system(size: 16)).padding(.horizontal, 14).padding(.vertical, 10)
                .background(P.surface).clipShape(RoundedRectangle(cornerRadius: 18))
            Spacer(minLength: 48)
        }
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            if item.his {
                Spacer(minLength: 48)
                if item.pending { ProgressView().scaleEffect(0.7) }
            }
            VStack(alignment: item.his ? .trailing : .leading, spacing: 4) {
                content
                if item.his, item.kind == .voice {
                    if item.heard == false {
                        Text("没认出是你的声音，她没当成你说的").font(.system(size: 12)).foregroundStyle(P.danger)
                    } else if !item.text.isEmpty {
                        Text(item.text).font(.system(size: 12)).foregroundStyle(P.muted)
                    }
                }
            }
            if !item.his { Spacer(minLength: 48) }
        }
    }

    @ViewBuilder var content: some View {
        switch item.kind {
        case .text where item.link.flatMap({ URL(string: $0) }) != nil:
            Link(destination: URL(string: item.link!)!) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("▶ " + item.text).font(.system(size: 16)).foregroundStyle(P.text)
                    Text("在B站打开").font(.system(size: 12)).foregroundStyle(P.accent)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(P.surface).clipShape(RoundedRectangle(cornerRadius: 18))
            }
        case .text:
            Text(item.text).font(.system(size: 16)).foregroundStyle(item.his ? .white : P.text)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(item.his ? P.accent : P.surface).clipShape(RoundedRectangle(cornerRadius: 18))
                .textSelection(.enabled)
        case .photo:
            VStack(alignment: .trailing, spacing: 4) {
                if let image = chat.picture(item.id) {
                    Image(uiImage: image).resizable().scaledToFit().frame(maxWidth: 200, maxHeight: 260)
                        .clipShape(RoundedRectangle(cornerRadius: 14)).onTapGesture(perform: look)
                }
                if !item.text.isEmpty { Text(item.text).font(.system(size: 14)).foregroundStyle(P.muted) }
            }
        case .voice:
            if item.his {
                voice.foregroundStyle(.white).padding(.horizontal, 14).padding(.vertical, 10)
                    .frame(width: CGFloat(min(220, 76 + item.ms / 1000 * 6)), alignment: .trailing)
                    .background(P.accent).clipShape(RoundedRectangle(cornerRadius: 18))
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    voice.foregroundStyle(P.accent)
                    Text(item.text).font(.system(size: 16)).foregroundStyle(P.text).textSelection(.enabled)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(P.surface).clipShape(RoundedRectangle(cornerRadius: 18))
            }
        }
    }

    var voice: some View {
        Button(action: play) {
            HStack(spacing: 6) {
                Image(systemName: playing ? "stop.fill" : "play.fill").font(.system(size: 13))
                Image(systemName: "waveform").font(.system(size: 15))
                Text("\(max(1, item.ms / 1000))″").font(.system(size: 14, weight: .medium))
            }
        }
        .buttonStyle(.plain)
    }
}

struct TimeLine: View {
    let date: Date

    var style: Date.FormatStyle {
        Calendar.current.isDateInToday(date) ? .dateTime.hour().minute() : .dateTime.month().day().hour().minute()
    }

    var body: some View {
        Text(date, format: style).font(.system(size: 11)).foregroundStyle(P.muted).padding(.top, 4)
    }
}

/// While he holds the button: how long, how loud, and that sliding up cancels.
struct RecordingBadge: View {
    @ObservedObject var recorder: Recorder

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "mic.fill").font(.system(size: 34)).foregroundStyle(P.accent)
            Capsule().fill(P.accent).frame(width: 30 + CGFloat(recorder.level) * 110, height: 6)
                .animation(.linear(duration: 0.1), value: recorder.level)
            TimelineView(.periodic(from: recorder.started, by: 1)) { context in
                let seconds = Int(context.date.timeIntervalSince(recorder.started))
                Text(String(format: "%d:%02d", seconds / 60, seconds % 60)).font(.system(size: 15, weight: .medium))
                    .foregroundStyle(P.text)
            }
            Text("松开发送 · 上滑取消").font(.system(size: 12)).foregroundStyle(P.muted)
        }
        .padding(22)
        .background(P.surface)
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .shadow(color: .black.opacity(0.12), radius: 16)
        .allowsHitTesting(false)
    }
}

/// Hold to record, let go to send, slide up to cancel, the way messaging apps do it.
struct HoldToTalk: View {
    @ObservedObject var recorder: Recorder
    let title: String
    var shortest = 600                          // ms: shorter is a slip of the finger
    let sent: (Data, Int) -> Void
    let failed: (String) -> Void
    @State var holding = false
    @State var cancelling = false

    var body: some View {
        Text(recorder.recording ? (cancelling ? "松开手指，取消" : "松开 发送") : title)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(recorder.recording ? .white : P.text)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(recorder.recording ? (cancelling ? P.danger : P.accent) : P.surface)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(P.border))
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if !holding {
                        holding = true
                        begin()
                    }
                    cancelling = value.translation.height < -60
                }
                .onEnded { _ in
                    holding = false
                    finish()
                })
    }

    func begin() {
        switch AVAudioSession.sharedInstance().recordPermission {
        case .granted:
            do {
                try recorder.start()
            } catch {
                failed("麦克风没打开，再试一次")
            }
        case .undetermined:
            AVAudioSession.sharedInstance().requestRecordPermission { _ in }
        default:
            failed("没有麦克风权限：在 iPhone 的设置里给 Wife 打开麦克风")
        }
    }

    func finish() {
        guard recorder.recording else { return }
        let (recording, ms) = recorder.stop()
        if !cancelling, ms >= shortest { sent(recording, ms) }
        cancelling = false
    }
}

/// A photo he sent, full screen; a tap closes it.
struct PhotoView: View {
    let image: UIImage?
    @Environment(\.dismiss) var dismiss

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image { Image(uiImage: image).resizable().scaledToFit() }
        }
        .onTapGesture { dismiss() }
    }
}

/// The camera, for a quick photo to send her.
struct Camera: UIViewControllerRepresentable {
    let taken: (UIImage) -> Void
    @Environment(\.dismiss) var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: Camera

        init(_ parent: Camera) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage { parent.taken(image) }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}
