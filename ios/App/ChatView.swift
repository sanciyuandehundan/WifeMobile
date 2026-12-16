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

    private var settling: Bool { wife.sleeping || relay.settling }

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

    private var header: some View {
        HStack(spacing: 12) {
            PresenceAvatar(size: 46)
            VStack(alignment: .leading, spacing: 3) {
                Text(wife.her).font(.headline).foregroundStyle(P.text)
                Text(player.playing == nil ? wife.presence : "在听语音…")
                    .font(.footnote).foregroundStyle(settling ? P.nightLight : P.muted)
            }
            .lineLimit(1).minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            HStack(spacing: 0) {
                shortcut("耳机陪伴", "headphones", relay.enabled ? P.accent : P.text) { computerAudio = true }
                shortcut("通话", "phone.fill", P.accent, wife.call)
                shortcut("偏好", "slider.horizontal.3", P.text) { settings = true }
            }
            .padding(2).floating(Capsule(), opaque: reduceTransparency)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func shortcut(_ name: String, _ icon: String, _ color: Color, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.body.weight(.medium)).foregroundStyle(color)
                .frame(width: 44, height: 44).contentShape(Circle())
        }
        .buttonStyle(.plain).accessibilityLabel(Text(name))
    }

    private var welcome: some View {
        HStack(spacing: 16) {
            Image(systemName: settling ? "moon.stars.fill" : "heart.fill")
                .font(.title2).foregroundStyle(settling ? P.awake : P.accent)
                .frame(width: 48, height: 48).background(P.soft, in: Circle())
                .accessibilityHidden(true)
            Text("今天过得怎么样？有想说的，就从这里开始吧。")
                .font(.body).foregroundStyle(P.text).lineSpacing(4)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(22).background(P.welcome, in: RoundedRectangle(cornerRadius: 24))
    }

    var conversation: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 10) {
                    if wife.items.isEmpty && wife.typing.isEmpty { welcome }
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

    private var controls: some View {
        VStack(spacing: 8) {
            quickActions.floating(Capsule(), opaque: reduceTransparency)
            bar.floating(RoundedRectangle(cornerRadius: 27), opaque: reduceTransparency)
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
    }

    @ViewBuilder private var dock: some View {
        if #available(iOS 26.0, *), !reduceTransparency {
            GlassEffectContainer(spacing: 4) { controls }
        } else {
            controls
        }
    }

    var quickActions: some View {
        HStack(spacing: 2) {
            quick(speaking ? "打字" : "说话", speaking ? "keyboard" : "mic", speaking) { speaking.toggle() }
            quick(settling ? "停下哄睡" : "哄睡", settling ? "moon.fill" : "moon", settling) {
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
                    Image(systemName: "arrow.up").font(.system(size: 16, weight: .bold)).foregroundStyle(P.onAccent)
                        .frame(width: 44, height: 44).background(P.accent).clipShape(Circle())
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

struct ComputerAudioView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var relay: ComputerAudio

    var body: some View {
        VStack(spacing: 0) {
            TopBar(title: "耳机陪伴", done: { dismiss() })
            ScrollView {
                VStack(spacing: 14) { ListeningCards(relay: relay) }.padding(16)
            }
        }
        .foregroundStyle(P.text).tint(P.accent)
        .background(P.window.ignoresSafeArea())
    }
}

struct ListeningCards: View {
    @EnvironmentObject private var wife: Wife
    @ObservedObject var relay: ComputerAudio

    var body: some View {
        Card {
            Heading("听觉与身边感")
            Toggle("把电脑声音转到耳机", isOn: Binding(get: { relay.enabled }, set: wife.setComputerAudio))
                .disabled(wife.inCall || !wife.paired)
            Text(relay.enabled ? (relay.activity ?? relay.status) : "在电脑上选好播放设备，戴上耳机就能听。")
                .font(.footnote).foregroundStyle(P.muted)
            Picker("姿势", selection: $relay.profile) {
                ForEach(HeadPose.Profile.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.segmented)
            if relay.tracking {
                Button("把现在的方向设为正前方") { relay.calibrate() }
                if relay.roomAnchored {
                    Button("用手机重新对齐房间方向") { relay.alignToRoom() }
                }
            } else {
                Text("耳机能跟着你转头时，就可以对齐房间方向。").font(.footnote).foregroundStyle(P.muted)
            }
        }
        .onAppear { relay.prepareAnchorPanel() }
        .onChange(of: relay.tracking) { _ in relay.prepareAnchorPanel() }
        Card {
            slider("电脑媒体", $relay.mediaVolume)
            slider("她的声音", $relay.wifeVolume)
            slider("哄睡", $relay.bedVolume)
            Toggle("哄我睡", isOn: Binding(get: { wife.sleeping || relay.settling }, set: { _ in wife.toggleSleep() }))
                .disabled(relay.enabled ? relay.activity == nil : !wife.sleepAvailable || !wife.connected)
        }
    }

    private func slider(_ title: String, _ volume: Binding<Double>) -> some View {
        HStack {
            Text(title).font(.subheadline).foregroundStyle(P.text).frame(minWidth: 66, alignment: .leading)
            Slider(value: volume, in: 0...1) { Text(title) }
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
                    Text("打开看看").font(.system(size: 12)).foregroundStyle(P.accent)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(P.surface).clipShape(RoundedRectangle(cornerRadius: 18))
            }
        case .text:
            Text(item.text).font(.system(size: 16)).foregroundStyle(item.his ? P.onAccent : P.text)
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
                voice.foregroundStyle(P.onAccent).padding(.horizontal, 14).padding(.vertical, 10)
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
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            do {
                try recorder.start()
            } catch {
                failed("麦克风没打开，再试一次")
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
        default:
            failed("没有麦克风权限：在 iPhone 的设置里给 Wife 打开麦克风")
        }
    }

    func finish() {
        guard recorder.recording else { return }
        let (recording, ms) = recorder.stop()
        if !cancelling {
            if ms >= shortest { sent(recording, ms) }
            else { failed("这段有点短，按住再说一次吧") }
        }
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
