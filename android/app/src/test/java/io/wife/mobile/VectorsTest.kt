package io.wife.mobile

import io.wife.mobile.link.Bencode
import io.wife.mobile.link.Session
import io.wife.mobile.link.Link
import io.wife.mobile.link.Crypto
import io.wife.mobile.link.Dht
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.net.InetSocketAddress

/** The phone must produce the same bytes as the computer (pc/tests/vectors.json, made by pc/tests/vectors.py). */
class VectorsTest {
    private val v = JSONObject(javaClass.classLoader!!.getResource("vectors.json")!!.readText())
    private fun JSONObject.hex(key: String) = getString(key).chunked(2).map { it.toInt(16).toByte() }.toByteArray()
    private fun ByteArray.hex() = joinToString("") { "%02x".format(it) }

    @Test
    fun addressCode() {
        val beacon = v.getJSONObject("beacon")
        val saved = JSONObject().put("dev", Crypto.b64(beacon.hex("dev")))
            .put("key", Crypto.b64(v.getJSONObject("link").hex("key")))
        val uri = beacon.getString("uri")
        assertEquals("家", Link.decodeHereURI(saved, uri)!!.getString("name"))
        assertEquals(null, Link.decodeHereURI(saved, uri + "x"))
        assertEquals(null, Link.decodeHereURI(saved, uri.substringBefore("&p=") + "&p=" +
            beacon.getString("mail").substringAfterLast(":")))
    }

    @Test
    fun hkdf() {
        val h = v.getJSONObject("hk")
        assertEquals(h.getString("out"), Crypto.hk(h.hex("ikm"), h.hex("info")).hex())
    }

    @Test
    fun sealedMessagesMatchAndOpen() {
        val s = v.getJSONObject("seal")
        val sealed = Crypto.seal(s.hex("key"), s.getString("json"), s.hex("aad"), s.hex("nonce"))
        assertEquals(s.getString("out"), sealed.hex())
        assertEquals("where", Crypto.open(s.hex("key"), sealed, s.hex("aad"))!!.getString("type"))
        assertEquals(null, Crypto.open(s.hex("key"), sealed, "WP1".toByteArray()))
    }

    @Test
    fun linkKeyFromThePairingCode() {
        val l = v.getJSONObject("link")
        assertEquals(l.getString("phone_public"), Crypto.x25519Public(l.hex("phone_private")).hex())
        assertEquals(l.getString("key"),
                     Crypto.linkKey(l.hex("phone_private"), l.hex("phone_public"), l.hex("pc_public"), l.hex("secret")).hex())
    }

    @Test
    fun theDaysDhtKeyAndSignature() {
        val d = v.getJSONObject("dht")
        val seed = Crypto.dhtSeed(v.getJSONObject("link").hex("key"), d.getInt("day"))
        assertEquals(d.getString("public"), Crypto.edPublic(seed).hex())
        val signed = Dht.signed("pc".toByteArray(), 5, "v".toByteArray())
        assertEquals(d.getString("signed"), signed.hex())
        assertEquals(d.getString("signature"), Crypto.edSign(seed, signed).hex())
        assertTrue(Crypto.edVerify(d.hex("public"), signed, d.hex("signature")))
    }

    @Test
    fun sessionKeysAndTheFirstPacket() {
        val c = v.getJSONObject("session")
        val (toPc, toPhone) = Crypto.sessionKeys(c.hex("phone_e_private"), c.hex("pc_e_public"), v.getJSONObject("link").hex("key"),
                                              c.hex("sid"), c.hex("phone_e_public"), c.hex("pc_e_public"))
        assertEquals(c.getString("to_pc"), toPc.hex())
        assertEquals(c.getString("to_phone"), toPhone.hex())
        val sent = mutableListOf<ByteArray>()
        val there = InetSocketAddress("127.0.0.1", 1)
        Session({ data, _ -> sent += data }, c.hex("sid"), toPc, toPhone, there).message("""{"type":"say","text":"你好"}""")
        assertEquals(c.getString("first_message_packet"), sent[0].hex())
        val heard = mutableListOf<JSONObject>()
        val computer = Session({ _, _ -> }, c.hex("sid"), toPhone, toPc, there).apply { onMessage = { heard += it } }
        computer.received(sent[0], there)
        computer.received(sent[0], there)                     // replayed: ignored
        assertEquals(listOf("你好"), heard.map { it.getString("text") })
    }

    @Test
    fun longMessagesArriveWhole() {
        val sent = mutableListOf<ByteArray>()
        val there = InetSocketAddress("127.0.0.1", 1)
        val key1 = Crypto.bytes(32)
        val key2 = Crypto.bytes(32)
        val text = "她记得的事。".repeat(800)
        Session({ data, _ -> sent += data }, byteArrayOf(1, 2, 3, 4), key1, key2, there).message(JSONObject().put("text", text))
        val heard = mutableListOf<JSONObject>()
        val phone = Session({ _, _ -> }, byteArrayOf(1, 2, 3, 4), key2, key1, there).apply { onMessage = { heard += it } }
        sent.reversed().forEach { phone.received(it, there) }  // out of order on the way
        assertTrue(sent.size > 10)
        assertEquals(text, heard.single().getString("text"))
    }

    @Test
    fun bencodeLikeTheComputer() {
        val b = v.getJSONObject("bencode")
        val encoded = Bencode.encode(mapOf("t" to "aa".toByteArray(), "y" to "q", "q" to "ping", "a" to mapOf("id" to "abc".toByteArray())))
        assertEquals(b.getString("encoded"), encoded.hex())
        val back = Bencode.decode(encoded) as Map<*, *>
        assertArrayEquals("abc".toByteArray(), (back["a"] as Map<*, *>)["id"] as ByteArray)
    }
}
