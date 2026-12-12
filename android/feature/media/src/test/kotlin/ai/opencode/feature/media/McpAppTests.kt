package ai.opencode.feature.media

import ai.opencode.feature.media.mcpapp.McpApp
import ai.opencode.feature.media.mcpapp.McpAppBridge
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class McpAppTests {
    private val uri = "ui://charts/view.html"
    private val contents = listOf(
        json(
            """{"uri":"ui://charts/view.html","mimeType":"text/html;profile=mcp-app","text":"<p>hi</p>","_meta":{"ui":{"csp":{
            "connectDomains":["https://api.example.com","https://*.example.org:8443","'unsafe-inline'","https://a.example; script-src *"]}}}}""",
        ),
    )
    private val posted = mutableListOf<JsonObject>()
    private val opened = mutableListOf<String>()
    private val bridge = McpAppBridge(
        csp = McpApp.document(contents, uri)!!.csp,
        toolInput = json("""{"city":"Oslo"}"""),
        toolResult = json("""{"content":[{"type":"text","text":"4 °C"}]}"""),
        version = "1.0",
        locale = "en-US",
        theme = { "dark" },
        call = { _, _ -> JsonObject(emptyMap()) },
        read = { contents },
        openLink = { opened += it },
        resize = {},
        post = { posted += it },
    )

    private fun json(text: String) = Json.parseToJsonElement(text).jsonObject

    @Test
    fun viewReachesOnlyTheOriginsItsServerDeclared() {
        val document = McpApp.document(contents, uri)!!
        assertEquals(listOf("https://api.example.com", "https://*.example.org:8443"), document.csp.connectDomains)
        val policy = McpApp.policy(document.csp)
        assertTrue(policy, policy.contains("; connect-src https://api.example.com https://*.example.org:8443; frame-src 'none';"))
        // The policy is parsed before anything the server sent.
        val page = McpApp.hostPage(document, "charts app")
        assertTrue(page, page.contains("<head><meta http-equiv=\"Content-Security-Policy\" content=\"frame-src 'none'\">"))
        assertTrue(page, page.contains("srcdoc=\"<!doctype html><meta http-equiv=&quot;Content-Security-Policy&quot; content=&quot;default-src 'none';"))
    }

    @Test
    fun viewGetsItsCallOnceItIsInitialized() = runTest {
        bridge.receive(json("""{"jsonrpc":"2.0","id":1,"method":"ui/initialize","params":{"protocolVersion":"2026-01-26"}}"""))
        val context = posted.single()["result"]!!.jsonObject["hostContext"]!!.jsonObject
        assertEquals(JsonPrimitive("dark"), context["theme"])
        assertEquals(JsonPrimitive("mobile"), context["platform"])
        posted.clear()
        bridge.receive(json("""{"jsonrpc":"2.0","method":"ui/notifications/initialized"}"""))
        assertEquals(
            listOf(
                json("""{"jsonrpc":"2.0","method":"ui/notifications/tool-input","params":{"arguments":{"city":"Oslo"}}}"""),
                json("""{"jsonrpc":"2.0","method":"ui/notifications/tool-result","params":{"content":[{"type":"text","text":"4 °C"}]}}"""),
            ),
            posted,
        )
    }

    @Test
    fun viewOpensOnlyWebAndMailLinks() = runTest {
        for (url in listOf("javascript:alert(1)", "intent://scan/#Intent;scheme=zxing;end", "file:///data/data", "opencode://pair?code=1")) {
            bridge.receive(json("""{"jsonrpc":"2.0","id":2,"method":"ui/open-link","params":{"url":"$url"}}"""))
        }
        assertEquals(emptyList<String>(), opened)
        assertEquals(List(4) { JsonPrimitive(-32602) }, posted.map { it["error"]!!.jsonObject["code"] })
        for (url in listOf("https://example.com/a", "mailto:a@example.com?subject=Hello world")) {
            bridge.receive(json("""{"jsonrpc":"2.0","id":3,"method":"ui/open-link","params":{"url":"$url"}}"""))
        }
        assertEquals(listOf("https://example.com/a", "mailto:a@example.com?subject=Hello world"), opened)
    }
}
