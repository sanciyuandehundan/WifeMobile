package io.wife.mobile

import org.json.JSONArray
import org.json.JSONObject
import org.json.JSONTokener
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption.ATOMIC_MOVE
import java.security.MessageDigest

/** One line in the conversation with her (protocol.md 消息): his words, voice messages and photos, and hers. His wait
 *  as ``pending`` until the computer says it has them; ``phone``: said by her brain on this phone. */
data class Item(
    val id: String,
    val his: Boolean,
    val t: Long,
    val kind: String,                       // text, voice or photo
    val text: String,                       // typed or said; under his voice what she heard, with hers what she said
    val ms: Int = 0,
    val pending: Boolean = false,
    val heard: Boolean? = null,             // his voice message: null not heard yet, false not his voice
    val phone: Boolean = false,
    val link: String = "",                  // hers: a video she wants him to see, ``text`` its title
) {
    fun json(): JSONObject = JSONObject().put("id", id).put("his", his).put("t", t).put("kind", kind).put("text", text)
        .put("ms", ms).put("pending", pending).put("heard", heard ?: JSONObject.NULL).put("phone", phone).put("link", link)

    companion object {
        fun of(o: JSONObject) = Item(o.getString("id"), o.getBoolean("his"), o.getLong("t"), o.getString("kind"),
                                     o.optString("text"), o.optInt("ms"), o.optBoolean("pending"),
                                     if (o.isNull("heard")) null else o.getBoolean("heard"), o.optBoolean("phone"),
                                     o.optString("link"))
    }
}

/** One character's conversation, with recordings and photos beside chat.json. */
class Chat(private val folder: File) {
    private val list = mutableListOf<Item>()
    val key: String get() = folder.name

    init {
        val saved = File(folder, "chat.json")
        if (saved.isFile) {
            val history = JSONTokener(saved.readText()).nextValue()
            val array = if (history is JSONObject) history.getJSONArray("items") else history as JSONArray
            for (i in 0 until array.length()) list += Item.of(array.getJSONObject(i))
            if (history !is JSONObject || history.optInt("fixedVersion") < VERSION) {
                repairOrder()
                save()
            }
        }
    }

    private fun repairOrder() {
        fun inverted(at: Int) = at + 1 < list.size && !list[at].his && list[at].link.isEmpty() && list[at + 1].let {
            it.his && !it.pending && it.heard != false && it.t - list[at].t in 0L..90_000L
        }
        var unanswered = 0
        var at = 0
        while (at < list.size) {
            if (list[at].his) unanswered++
            else if (unanswered > 0 && list[at].link.isEmpty()) unanswered--
            else if (inverted(at)) {
                val next = at + 2
                val forward = next < list.size && !list[next].his && list[next].t >= list[at + 1].t && !inverted(next)
                if (!forward) {
                    val her = list[at]
                    list[at] = list[at + 1]
                    list[++at] = her
                }
            }
            at++
        }
        for (i in 1 until list.size) {
            if (list[i].t <= list[i - 1].t) list[i] = list[i].copy(t = list[i - 1].t + 1)
        }
    }

    @get:Synchronized val items: List<Item> get() = list.toList()

    @Synchronized fun has(id: String) = list.any { it.id == id }

    private fun safeFile(id: String, ext: String): File {
        val safe = id.replace('/', '_').replace('\\', '_').replace("..", "_").take(96).ifEmpty { "unknown" }
        return File(folder, "$safe.$ext")
    }

    @Synchronized
    fun add(item: Item, voice: ByteArray? = null, photo: ByteArray? = null): Item {
        folder.mkdirs()
        voice?.let { safeFile(item.id, "opus").writeBytes(it) }
        photo?.let { safeFile(item.id, "jpg").writeBytes(it) }
        val previous = list.lastOrNull()
        val appended = if (previous != null && item.t <= previous.t) item.copy(t = previous.t + 1) else item
        list += appended
        save()
        return appended
    }

    @Synchronized
    fun update(id: String, voice: ByteArray? = null, change: (Item) -> Item) {
        val at = list.indexOfFirst { it.id == id }
        if (at < 0) return
        voice?.let { safeFile(id, "opus").writeBytes(it) }
        list[at] = change(list[at])
        save()
    }

    fun voice(id: String): ByteArray? = safeFile(id, "opus").takeIf { it.exists() }?.readBytes()
    fun photo(id: String): ByteArray? = safeFile(id, "jpg").takeIf { it.exists() }?.readBytes()

    private fun save() {
        val file = File(folder, "chat.json.new")
        file.writeText(JSONObject().put("fixedVersion", VERSION).put("items", JSONArray(list.map { it.json() })).toString())
        Files.move(file.toPath(), File(folder, "chat.json").toPath(), ATOMIC_MOVE)
    }

    companion object {
        private const val VERSION = 1

        fun characterKey(character: String, name: String): String? {
            if (character.isEmpty() && name.isEmpty()) return null
            val identity = if (character.isEmpty()) "name:$name" else "id:$character"
            return MessageDigest.getInstance("SHA-256").digest(identity.toByteArray()).take(8).joinToString("") { "%02x".format(it) }
        }

        fun archiveLegacy(root: File, characters: File) {
            val index = File(root, "chat.json")
            if (!index.isFile) return
            val archive = File(characters, "legacy").apply { mkdirs() }
            for (file in root.listFiles().orEmpty().filter { it.extension in listOf("opus", "jpg") }) {
                Files.move(file.toPath(), File(archive, file.name).toPath())
            }
            Files.move(index.toPath(), File(archive, index.name).toPath())
            Chat(archive)
        }
    }
}
