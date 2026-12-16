package io.wife.mobile

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class ChatTest {
    @get:Rule val temporary = TemporaryFolder()

    @Test
    fun connectionDoesNotDependOnPlaybackOrAvatar() {
        val screen = Screen(connected = true, awake = false, muted = true, avatarId = "new")
        assertEquals("已连上电脑", screen.connectionStatus)
        assertEquals("", screen.cachedAvatarId)
        assertEquals("已连上电脑", screen.copy(sleeping = true, connecting = true).connectionStatus)
        assertEquals("正在连接", Screen(connecting = true).connectionStatus)
        assertEquals("未连接电脑", Screen().connectionStatus)
    }

    @Test
    fun migrationKeepsLegacyMessagesAndAttachmentsOutOfActiveRoles() {
        val root = temporary.root
        val roles = File(root, "characters")
        val old = File(root, "chat.json")
        val voice = byteArrayOf(1, 2, 3)
        old.writeText(JSONArray(listOf(Item("reply", false, 1000, "voice", "你好").json(),
                                       Item("sent", true, 1005, "text", "在吗").json())).toString())
        File(root, "reply.opus").writeBytes(voice)
        Chat.archiveLegacy(root, roles)
        Chat.archiveLegacy(root, roles)

        val legacy = Chat(File(roles, "legacy"))
        assertEquals(listOf("sent", "reply"), legacy.items.map { it.id })
        assertEquals(listOf(1005L, 1006L), legacy.items.map { it.t })
        assertArrayEquals(voice, legacy.voice("reply"))
        assertEquals(1, JSONObject(File(roles, "legacy/chat.json").readText()).getInt("fixedVersion"))
        assertTrue(!old.exists())

        val first = File(roles, Chat.characterKey("../角色/α", "角色甲")!!)
        assertEquals("d5cbd0ab2c84c636", first.name)
        val chat = Chat(first)
        assertTrue(chat.items.isEmpty())
        chat.add(Item("from-her", false, 2000, "text", "先说一句"))
        chat.add(Item("from-him", true, 1990, "text", "收到"))
        assertEquals(listOf("from-her", "from-him"), Chat(first).items.map { it.id })
        assertEquals(2001L, Chat(first).items.last().t)
        assertTrue(Chat(File(roles, Chat.characterKey("second", "角色甲")!!)).items.isEmpty())
    }
}
