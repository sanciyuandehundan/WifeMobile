package io.wife.mobile.link

import java.io.ByteArrayOutputStream

/** BitTorrent DHT Bencode 编解码（带最大嵌套深度与边界校验防畸形包越界或栈溢出：audit-1117）。 */
object Bencode {
    private const val MAX_DEPTH = 32

    fun encode(value: Any): ByteArray = ByteArrayOutputStream().also { write(it, value) }.toByteArray()

    private fun write(out: ByteArrayOutputStream, value: Any) {
        when (value) {
            is Int, is Long -> out.write("i${value}e".toByteArray())
            is ByteArray -> { out.write("${value.size}:".toByteArray()); out.write(value) }
            is String -> write(out, value.toByteArray(Charsets.ISO_8859_1))
            is List<*> -> { out.write('l'.code); value.forEach { write(out, it!!) }; out.write('e'.code) }
            is Map<*, *> -> {
                out.write('d'.code)
                for ((key, item) in value.entries.sortedBy { it.key as String }) {
                    write(out, key as String)
                    write(out, item!!)
                }
                out.write('e'.code)
            }
            else -> throw IllegalArgumentException("cannot bencode ${value::class}")
        }
    }

    fun decode(data: ByteArray): Any {
        val (value, end) = read(data, 0, 0)
        require(end == data.size) { "trailing data" }
        return value
    }

    private fun read(data: ByteArray, at: Int, depth: Int): Pair<Any, Int> {
        require(depth < MAX_DEPTH && at < data.size) { "bad bencode at $at" }
        var i = at
        return when (data[i].toInt().toChar()) {
            'i' -> {
                val end = data.indexOf('e'.code.toByte(), i)
                require(end > i + 1) { "empty int" }
                String(data, i + 1, end - i - 1).toLong() to end + 1
            }
            'l' -> {
                val items = mutableListOf<Any>()
                i++
                while (i < data.size && data[i] != 'e'.code.toByte()) {
                    read(data, i, depth + 1).let { items += it.first; i = it.second }
                }
                require(i < data.size && data[i] == 'e'.code.toByte()) { "unclosed list" }
                items to i + 1
            }
            'd' -> {
                val items = LinkedHashMap<String, Any>()
                i++
                while (i < data.size && data[i] != 'e'.code.toByte()) {
                    val (key, afterKey) = read(data, i, depth + 1)
                    require(key is ByteArray) { "dict key must be bytes" }
                    val (item, afterItem) = read(data, afterKey, depth + 1)
                    items[String(key, Charsets.ISO_8859_1)] = item
                    i = afterItem
                }
                require(i < data.size && data[i] == 'e'.code.toByte()) { "unclosed dict" }
                items to i + 1
            }
            in '0'..'9' -> {
                val colon = data.indexOf(':'.code.toByte(), i)
                val len = String(data, i, colon - i).toInt()
                require(len >= 0 && len <= data.size - colon - 1) { "string runs past the end" }
                val start = colon + 1
                val end = start + len
                data.copyOfRange(start, end) to end
            }
            else -> throw IllegalArgumentException("bad bencode at $i")
        }
    }

    private fun ByteArray.indexOf(byte: Byte, from: Int): Int {
        for (j in from until size) if (this[j] == byte) return j
        throw IllegalArgumentException("unterminated")
    }
}
