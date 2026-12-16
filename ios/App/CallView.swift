import SwiftUI

struct CallView: View {
    @EnvironmentObject private var wife: Wife
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var since = Date()

    var body: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 16)
            PresenceAvatar(size: 132).padding(.bottom, 8)
            Text(wife.her).font(.title.bold()).foregroundStyle(P.text)
            HStack(spacing: 8) {
                if wife.cameraEnabled && wife.hostAllows("camera") {
                    Image(systemName: "camera.fill").foregroundStyle(P.accent)
                        .accessibilityLabel("正在分享画面")
                }
                Text(wife.presence)
                Text(since, style: .timer).monospacedDigit().fixedSize()
            }
            .font(.subheadline).foregroundStyle(P.muted)
            Text(wife.caption).font(.title3).foregroundStyle(P.text)
                .multilineTextAlignment(.center).lineSpacing(5).lineLimit(5)
                .truncationMode(.head).minimumScaleFactor(0.8)
                .padding(.horizontal, 24).frame(minHeight: 84)
            Spacer(minLength: 0)
            if !wife.note.isEmpty { Text(wife.note).font(.footnote).foregroundStyle(P.muted) }
            HStack(spacing: 2) {
                choice("desktopcomputer", "在电脑旁", wife.near) { wife.setNear(!wife.near) }
                choice("moon.fill", wife.sleeping ? "停下哄睡" : "哄睡", wife.sleeping, wife.toggleSleep)
                choice("speaker.slash.fill", wife.muted ? "打开声音" : "静音", wife.muted) { wife.muted.toggle() }
                choice("speaker.wave.2.fill", "外放", wife.speaker) { wife.speaker.toggle() }
            }
            .padding(10).floating(RoundedRectangle(cornerRadius: 36), opaque: reduceTransparency)
            Button(action: wife.hangUp) {
                Image(systemName: "phone.down.fill").font(.title).foregroundStyle(.white)
                    .frame(width: 72, height: 72).background(P.danger, in: Circle())
            }
            .accessibilityLabel("挂断").padding(.bottom, 10)
        }
        .padding(.horizontal, 16).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(LinearGradient(colors: [P.hero, P.window], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
    }

    private func choice(_ icon: String, _ title: String, _ on: Bool, _ flip: @escaping () -> Void) -> some View {
        Button(action: flip) {
            VStack(spacing: 6) {
                Image(systemName: icon).font(.title3).foregroundStyle(on ? P.onAccent : P.text)
                    .frame(width: 52, height: 52).background(on ? P.accent : P.surface, in: Circle())
                    .overlay(Circle().stroke(P.border))
                Text(title).font(.caption).foregroundStyle(P.text).lineLimit(1).minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain).accessibilityAddTraits(on ? [.isSelected] : [])
    }
}
