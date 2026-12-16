package io.wife.mobile

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.ExifInterface
import android.media.AudioManager
import androidx.core.content.ContextCompat
import io.wife.mobile.link.Crypto
import io.wife.mobile.link.Keep
import io.wife.mobile.link.Link
import io.wife.mobile.link.Session
import io.wife.mobile.link.Vault
import io.wife.mobile.voice.Player
import io.wife.mobile.voice.Voice
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File

data class Screen(
    val paired: Boolean = false,
    val computer: String = "",
    val her: String = "她",
    val avatarId: String = "",
    val avatar: Bitmap? = null,
    val panProtected: Boolean? = null,
    val connected: Boolean = false,
    val connecting: Boolean = false,
    val awake: Boolean? = null,           // is she awake on the computer
    val away: Boolean = false,            // has he left the computer (WifeBody's presence)
    val sleepAvailable: Boolean = false,
    val sleeping: Boolean = false,
    val muted: Boolean = false,
    val items: List<Item> = emptyList(),
    val typing: String = "",              // her reply as she writes it
    val call: Boolean = false,
    val near: Boolean = true,
    val speaker: Boolean = true,
    val voiceReplies: Boolean = false,    // she answers what he types (and photos) with her voice too
    val voiceprints: Int = 0,
    val enrolling: String = "",           // what the computer said about the last voiceprint recording
    val note: String = "",
) {
    val connectionStatus: String get() = when {
        connected -> "已连上电脑"
        connecting -> "正在连接"
        else -> "未连接电脑"
    }
    val cachedAvatarId: String get() = if (avatar == null) "" else avatarId
}

/** The app's one state: the link to the computer and the session on it (kept by LinkService), the conversation,
 *  and calls. */
object Wife {
    lateinit var keep: Keep
    lateinit var link: Link
    @Volatile lateinit var chat: Chat
        private set
    private lateinit var characters: File
    private var character = ""
    private lateinit var app: Context
    val screen = MutableStateFlow(Screen())
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    @Volatile var session: Session? = null
    @Volatile var front = false
    @Volatile private var voice: Voice? = null
    @Volatile private var bedtime: Voice? = null
    private val wake = Channel<Unit>(Channel.CONFLATED)
    @Volatile private var lastVoiceSent = 0L

    fun start(context: Context) {
        app = context.applicationContext
        ContextCompat.registerReceiver(app, object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                if (bedtime == null) return
                session?.message(JSONObject().put("type", "sleep").put("on", false))
                stopBedtime()
                note("耳机断开，哄睡停下了")
            }
        }, IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY), ContextCompat.RECEIVER_NOT_EXPORTED)
        keep = Vault(File(context.filesDir, "link.bin"))
        link = Link(keep).apply { onHere = { refresh() } }
        val chatRoot = File(context.filesDir, "chat")
        characters = File(chatRoot, "characters")
        Chat.archiveLegacy(chatRoot, characters)
        chat = Chat(File(characters, "unassigned"))
        screen.update { it.copy(voiceReplies = settings().getBoolean("voiceReplies", false)) }
        refresh()
        shown()
    }

    @Synchronized
    fun refresh() {
        val saved = keep.load()
        val here = saved.optJSONObject("here") ?: JSONObject()
        showRole(saved.optString("her"), saved.optString("character"), saved.optString("avatar_id"))
        screen.update { it.copy(paired = saved.has("key"), computer = here.optString("name")) }
    }

    private fun avatarFile(id: String) = File(app.cacheDir, "wife-avatar-${Chat.characterKey(id, "")}.jpg")

    private fun showRole(name: String, character: String, avatarId: String) {
        this.character = character
        val key = Chat.characterKey(character, name) ?: "unassigned"
        val changed = key != chat.key
        if (changed) {
            chat = Chat(File(characters, key))
            Player.stop()
        }
        val current = screen.value
        val avatar = when {
            avatarId.isEmpty() -> null
            avatarId == current.avatarId -> current.avatar
            else -> BitmapFactory.decodeFile(avatarFile(avatarId).path)
        }
        screen.update { it.copy(her = name.ifEmpty { "她" }, avatarId = avatarId, avatar = avatar,
                                items = chat.items, typing = if (changed) "" else it.typing) }
    }

    private fun rememberRole(message: JSONObject) {
        val name = message.optString("name")
        val character = message.optString("character")
        val avatarId = message.optString("avatar_id")
        Chat.characterKey(character, name) ?: return
        val saved = keep.load()
        if (saved.optString("her") != name || saved.optString("character") != character || saved.optString("avatar_id") != avatarId) {
            keep.update {
                it.put("her", name).put("character", character).put("avatar_id", avatarId)
            }
        }
        showRole(name, character, avatarId)
    }

    private fun chatStore(message: JSONObject): Chat {
        if (!message.has("her") && !message.has("character")) return chat
        val key = Chat.characterKey(message.optString("character"), message.optString("her")) ?: "legacy"
        return if (key == chat.key) chat else Chat(File(characters, key))
    }

    fun note(text: String) = screen.update { it.copy(note = text) }

    private fun settings() = app.getSharedPreferences("wife", Context.MODE_PRIVATE)

    fun voiceReplies(on: Boolean) {
        settings().edit().putBoolean("voiceReplies", on).apply()
        screen.update { it.copy(voiceReplies = on) }
    }

    private fun shown() = screen.update { it.copy(items = chat.items) }

    // ── the session, kept by LinkService ──

    /** Keeps a session to the computer: pinging every 45 s from the background (5 s with the app in front or in a
     *  call), dialling again when it drops, sooner when woken. */
    suspend fun keepConnected() {
        var wait = 2000L
        while (true) {
            if (!screen.value.paired) {
                withTimeoutOrNull(10_000) { wake.receive() }
                continue
            }
            screen.update { it.copy(connecting = true) }
            val made = link.dial(if (front || screen.value.call) 5 else 45) { session ->
                session.onMessage = ::heard
                session.onAudio = { seq, frame -> (voice ?: bedtime)?.heard(seq, frame) }
            }
            if (made == null) {
                screen.update { it.copy(connecting = false, connected = false, note = if (front) "等电脑上的她回来再试试。" else it.note) }
                withTimeoutOrNull(wait) { wake.receive() }
                wait = minOf(wait * 2, 60_000)
                continue
            }
            wait = 2000
            session = made
            screen.update { it.copy(connecting = false, connected = true, note = "") }
            made.message(hello(front))
            while (!made.closed) {
                made.tick()
                delay(100)
            }
            session = null
            link.session = null
            if (screen.value.call) stopCall(tell = false)
            stopBedtime()
            screen.update { it.copy(connected = false, awake = null, panProtected = null, sleepAvailable = false, typing = "") }
        }
    }

    /** The app came to the front or went behind it: the session's pace follows, and she knows he is on the phone. */
    fun foreground(on: Boolean) {
        front = on
        session?.let { s ->
            s.pingEvery = if (on || screen.value.call) 5000 else 45000
            s.message(JSONObject().put("type", "pace").put("ping", s.pingEvery / 1000))
            s.message(hello(on))
        }
        if (on) {
            LinkService.quiet(app)
            scope.launch { link.where() }                // at home: learn the computer's current addresses
            wake.trySend(Unit)
        }
    }

    fun connectNow() = wake.trySend(Unit)

    private fun hello(open: Boolean) =
        JSONObject().put("type", "hello").put("app", if (open) "open" else "standby").put("sleep", true)
            .put("avatar_id", screen.value.cachedAvatarId).put("voice_replies", screen.value.voiceReplies)

    fun setPanProtection(on: Boolean) {
        session?.message(JSONObject().put("type", "bt-pan").put("on", on))
    }

    // ── what the computer says ──

    @Synchronized
    private fun heard(message: JSONObject) {
        when (message.optString("type")) {
            "state" -> {
                rememberRole(message)
                screen.update {
                    it.copy(awake = message.optBoolean("awake"), away = message.optBoolean("away"),
                            panProtected = message.opt("bt_pan_protected") as? Boolean,
                            sleepAvailable = message.optBoolean("sleep"),
                            voiceprints = message.optInt("voiceprint", it.voiceprints))
                }
                if (message.optBoolean("awake")) resend()
            }
            "avatar" -> {
                val id = message.optString("id")
                if (id.isEmpty() || id != screen.value.avatarId || screen.value.avatar != null) return
                val jpeg = try { Crypto.unb64(message.optString("jpeg")) } catch (_: IllegalArgumentException) { return }
                val image = BitmapFactory.decodeByteArray(jpeg, 0, jpeg.size) ?: return
                screen.update { it.copy(avatar = image) }
                try { avatarFile(id).writeBytes(jpeg) } catch (_: java.io.IOException) { /* 保留内存头像 */ }
            }
            "sleep" -> {
                if (message.optBoolean("on")) startBedtime() else stopBedtime()
                if (message.has("note")) note(message.optString("note"))
            }
            "her" -> herSaid(message)
            "heard" -> {
                val store = chatStore(message)
                store.update(message.optString("id")) { it.copy(text = message.optString("text"), heard = message.optBoolean("ok", true)) }
                if (store === chat) shown()
            }
            "got" -> {
                val ids = message.optJSONArray("ids") ?: JSONArray()
                val store = chatStore(message)
                for (i in 0 until ids.length()) store.update(ids.getString(i)) { it.copy(pending = false) }
                if (store === chat) shown()
            }
            "reply" -> screen.update { it.copy(typing = if (message.optBoolean("final")) "" else message.optString("text")) }
            "cancel" -> screen.update { it.copy(typing = "") }
            "voiceprint" -> screen.update {
                it.copy(voiceprints = message.optInt("count", it.voiceprints), enrolling = message.optString("error").ifEmpty { "电脑记下了" })
            }
            "here" -> link.remember(message)
        }
    }

    private fun herSaid(message: JSONObject) {
        val id = message.optString("id").ifEmpty { return }
        val text = message.optString("text")
        val voice = message.optString("opus").takeIf(String::isNotEmpty)?.let(Crypto::unb64)
        val store = chatStore(message)
        val new = !store.has(id)
        if (new) {
            store.add(Item(id, false, message.optLong("t", System.currentTimeMillis()), if (voice == null) "text" else "voice",
                           text, message.optInt("ms"), link = message.optString("link")), voice = voice)
        } else if (voice != null) {                                  // her voice for words already here
            store.update(id, voice) { it.copy(kind = "voice", ms = message.optInt("ms")) }
        }
        session?.message(JSONObject().put("type", "got").put("ids", JSONArray().put(id)))
        if (store !== chat) return
        screen.update { it.copy(typing = "") }
        shown()
        if (!front && new) LinkService.notify(app, screen.value.her, if (message.has("link")) "给你看这个：$text" else text,
                                              screen.value.sleeping || screen.value.muted)
        else if (front && voice != null && !screen.value.call && !screen.value.sleeping && !screen.value.muted &&
                 (screen.value.voiceReplies || System.currentTimeMillis() - lastVoiceSent < 120_000)) {
            Player.play(id, voice, 48000, 2)                             // he spoke to her, or wants her voice: it plays
        }
    }

    // ── what he sends ──

    private fun newId() = Crypto.b64(Crypto.bytes(8))

    fun type(text: String) {
        val words = text.trim().ifEmpty { return }
        post(Item(newId(), true, System.currentTimeMillis(), "text", words, pending = true))
    }

    fun sendVoice(recording: ByteArray, ms: Int) {
        lastVoiceSent = System.currentTimeMillis()
        post(Item(newId(), true, System.currentTimeMillis(), "voice", "", ms, pending = true), voice = recording)
    }

    /** A photo, its longest side made at most 1600 pixels (protocol.md), turned the way the camera held it. */
    fun sendPhoto(data: ByteArray) {
        scope.launch(Dispatchers.IO) {
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeByteArray(data, 0, data.size, bounds)
            var sample = 1
            while (maxOf(bounds.outWidth, bounds.outHeight) / (sample * 2) >= 1600) sample *= 2
            val decoded = BitmapFactory.decodeByteArray(data, 0, data.size, BitmapFactory.Options().apply { inSampleSize = sample })
                ?: return@launch note("这张照片打不开")
            val scale = minOf(1f, 1600f / maxOf(decoded.width, decoded.height))
            val turn = when (ExifInterface(ByteArrayInputStream(data)).getAttributeInt(ExifInterface.TAG_ORIENTATION, 1)) {
                ExifInterface.ORIENTATION_ROTATE_90 -> 90f
                ExifInterface.ORIENTATION_ROTATE_180 -> 180f
                ExifInterface.ORIENTATION_ROTATE_270 -> 270f
                else -> 0f
            }
            val matrix = Matrix().apply { postScale(scale, scale); postRotate(turn) }
            val photo = Bitmap.createBitmap(decoded, 0, 0, decoded.width, decoded.height, matrix, true)
            val jpeg = ByteArrayOutputStream().also { photo.compress(Bitmap.CompressFormat.JPEG, 80, it) }.toByteArray()
            post(Item(newId(), true, System.currentTimeMillis(), "photo", "", pending = true), photo = jpeg)
        }
    }

    @Synchronized
    private fun post(item: Item, voice: ByteArray? = null, photo: ByteArray? = null) {
        if (chat.key == "unassigned") {
            note("先连上电脑，等她的名字显示出来再发消息")
            connectNow()
            return
        }
        val appended = chat.add(item, voice, photo)
        shown()
        val s = session
        when {
            s == null -> connectNow()
            screen.value.awake == true -> s.message(wire(appended))
            else -> s.message(JSONObject().put("type", "state").put("avatar_id", screen.value.cachedAvatarId))
        }
    }

    private fun wire(item: Item): JSONObject {
        val message = JSONObject().put("id", item.id).put("t", item.t).put("her", screen.value.her).put("character", character)
        if (screen.value.voiceReplies) message.put("voice", true)
        when (item.kind) {
            "voice" -> message.put("type", "voice").put("ms", item.ms).put("opus", Crypto.b64(chat.voice(item.id) ?: ByteArray(0)))
            "photo" -> message.put("type", "photo").put("jpeg", Crypto.b64(chat.photo(item.id) ?: ByteArray(0)))
            else -> message.put("type", "say").put("text", item.text)
        }
        return message
    }

    /** His items the computer has not confirmed: sent again whenever she is awake on a new session. */
    private fun resend() {
        val s = session ?: return
        for (item in chat.items) if (item.his && item.pending) s.message(wire(item))
    }

    fun play(item: Item) {
        if (Player.playing.value == item.id) return Player.stop()
        if (screen.value.sleeping || screen.value.muted) return
        chat.voice(item.id)?.let { Player.play(item.id, it, if (item.his) 16000 else 48000, if (item.his) 1 else 2) }
    }

    fun mute() {
        val muted = !screen.value.muted
        screen.update { it.copy(muted = muted) }
        voice?.muted = muted
        bedtime?.muted = muted
        if (muted) {
            Player.stop()
        }
    }

    fun toggleSleep() {
        val s = session
        val state = screen.value
        if (s == null || state.awake != true) return note("先连上电脑上的她")
        if (!state.sleepAvailable) return note("电脑上的 Wife 还没更新到哄睡版本")
        note("")
        s.message(JSONObject().put("type", "sleep").put("on", !state.sleeping))
    }

    private fun startBedtime() {
        val s = session ?: return
        if (screen.value.sleeping) return
        if (!screen.value.call) {
            Player.stop()
            val audio = Voice(app, s, playbackOnly = true).also { it.muted = screen.value.muted }
            bedtime = audio
            audio.start()
        }
        screen.update { it.copy(sleeping = true, note = "") }
    }

    private fun stopBedtime() {
        bedtime?.stop()
        bedtime = null
        screen.update { it.copy(sleeping = false) }
    }

    // ── a call (the microphone permission is granted) ──

    fun call(context: Context) {
        if (screen.value.sleeping) return note("先停下哄睡，再打电话")
        val s = session ?: run {
            note("还没连上电脑，连上了再打")
            connectNow()
            return
        }
        Player.stop()
        LinkService.calling(context, true)                             // Android lets the service use the microphone
        val v = Voice(context, s).also { it.speaker = screen.value.speaker; it.muted = screen.value.muted }
        voice = v
        v.start()
        s.pingEvery = 5000
        s.message(JSONObject().put("type", "call").put("on", true).put("near", screen.value.near))
        screen.update { it.copy(call = true, note = "") }
    }

    fun hangUp() = stopCall(tell = true)

    private fun stopCall(tell: Boolean) {
        if (tell) session?.message(JSONObject().put("type", "call").put("on", false))
        voice?.stop()
        voice = null
        LinkService.calling(app, false)
        screen.update { it.copy(call = false, sleeping = false) }
    }

    fun near(near: Boolean) {
        screen.update { it.copy(near = near) }
        if (screen.value.call) session?.message(JSONObject().put("type", "call").put("on", true).put("near", near))
    }

    fun speaker(on: Boolean) {
        screen.update { it.copy(speaker = on) }
        voice?.speaker = on
    }

    // ── his voiceprint, recorded on this phone ──

    fun enroll(recording: ByteArray) {
        val s = session ?: return screen.update { it.copy(enrolling = "还没连上电脑") }
        screen.update { it.copy(enrolling = "电脑正在记…") }
        s.message(JSONObject().put("type", "enroll").put("opus", Crypto.b64(recording)))
    }

    fun clearVoiceprint() {
        session?.message(JSONObject().put("type", "enroll").put("clear", true))
    }
}
