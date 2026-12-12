package ai.opencode.feature.media.mcpapp

import ai.opencode.server.OpenCodeClientError
import ai.opencode.server.model.AgentFileReference
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.add
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject
import java.time.ZoneId
import java.util.Base64
import kotlin.math.ceil

/** The origins a view's server declared for it (_meta.ui.csp); everything else stays closed. */
internal class McpAppCsp(
    val connectDomains: List<String>,
    val resourceDomains: List<String>,
    val frameDomains: List<String>,
    val baseUriDomains: List<String>,
)

internal class McpAppDocument(val html: String, val border: Boolean, val csp: McpAppCsp)

internal object McpApp {
    const val PROTOCOL = "2026-01-26"

    /** How tall a view starts, in dp, until it reports its own size. */
    const val INITIAL_HEIGHT = 160

    /** The tallest a view's box grows in the transcript, in dp. A taller view scrolls inside it. */
    const val MAX_HEIGHT = 480

    /** The host page's origin. Nothing is served from it, and only it is given the app's message port. */
    const val ORIGIN = "https://mcp-app.invalid"

    // An origin, optionally with a wildcard subdomain or port. Anything else could break out of its CSP directive.
    private val SOURCE = Regex("""(?:https?|wss?)://(?:\*\.)?[a-z0-9-]+(?:\.[a-z0-9-]+)*(?::(?:\d+|\*))?(?:/[\w\-./~%]*)?""", RegexOption.IGNORE_CASE)

    /** The view in a resource read's answer, or null when the server sent no HTML for it. */
    fun document(contents: List<JsonObject>, uri: String): McpAppDocument? {
        val part = contents.firstOrNull { it.string("uri") == uri } ?: contents.firstOrNull() ?: return null
        val mimeType = part.string("mimeType")
        if (mimeType != null && !mimeType.startsWith("text/html")) return null
        val html = part.string("text")
            ?: part.string("blob")?.let { runCatching { String(Base64.getMimeDecoder().decode(it)) }.getOrNull() }
            ?: return null
        val ui = (part["_meta"] as? JsonObject)?.get("ui") as? JsonObject
        val declared = ui?.get("csp") as? JsonObject
        fun sources(key: String): List<String> =
            (declared?.get(key) as? JsonArray).orEmpty().mapNotNull { (it as? JsonPrimitive)?.content }.filter(SOURCE::matches)
        return McpAppDocument(
            html = html,
            border = (ui?.get("prefersBorder") as? JsonPrimitive)?.booleanOrNull != false,
            csp = McpAppCsp(sources("connectDomains"), sources("resourceDomains"), sources("frameDomains"), sources("baseUriDomains")),
        )
    }

    /** Code may run however the view bundles it; the network and nested frames stay closed to undeclared origins. */
    fun policy(csp: McpAppCsp): String {
        val resources = csp.resourceDomains.joinToString(" ")
        fun directive(name: String, values: String) = "$name $values".trim()
        return listOf(
            "default-src 'none'",
            directive("script-src", "'self' 'unsafe-inline' 'unsafe-eval' blob: data: $resources"),
            directive("style-src", "'self' 'unsafe-inline' blob: data: $resources"),
            directive("img-src", "'self' data: blob: $resources"),
            directive("font-src", "'self' data: blob: $resources"),
            directive("media-src", "'self' data: blob: $resources"),
            directive("worker-src", "'self' blob: $resources"),
            directive("connect-src", csp.connectDomains.joinToString(" ").ifEmpty { "'none'" }),
            directive("frame-src", csp.frameDomains.joinToString(" ").ifEmpty { "'none'" }),
            "object-src 'none'",
            "form-action 'none'",
            directive("base-uri", csp.baseUriDomains.joinToString(" ").ifEmpty { "'self'" }),
        ).joinToString("; ")
    }

    /**
     * The page the WebView loads: the view in a sandboxed frame with no origin of its own. The page's own policy keeps
     * the frame from navigating to a site its server didn't declare.
     */
    fun hostPage(document: McpAppDocument, title: String): String {
        val view = "<!doctype html><meta http-equiv=\"Content-Security-Policy\" content=\"${policy(document.csp)}\">${document.html}"
        val frames = document.csp.frameDomains.joinToString(" ").ifEmpty { "'none'" }
        return "<!doctype html><html><head><meta http-equiv=\"Content-Security-Policy\" content=\"frame-src $frames\">" + HOST_PAGE +
            "<iframe id=\"view\" sandbox=\"allow-scripts allow-forms\" referrerpolicy=\"no-referrer\" title=\"" +
            attribute(title) + "\" srcdoc=\"" + attribute(view) + "\"></iframe></body></html>"
    }

    private fun attribute(value: String) = value.replace("&", "&amp;").replace("\"", "&quot;")

    private const val HOST_PAGE = """<meta name="viewport" content="width=device-width,initial-scale=1">
<style>body{margin:0;background:transparent}iframe{position:absolute;top:0;left:0;width:100%;height:100%;border:0}</style>
<script>
const frame = () => document.getElementById("view")
const view = () => frame().contentWindow
addEventListener("message", (event) => {
  if (event.source !== view()) return
  const data = event.data
  if (data && data.method === "ui/notifications/size-changed" && data.params && data.params.height > 0) frame().style.height = data.params.height + "px"
  if (data && data.method === "ui/open-link" && !navigator.userActivation.isActive) {
    view().postMessage({jsonrpc: "2.0", id: data.id, error: {code: -32000, message: "A link opens only after a tap on the view"}}, "*")
    return
  }
  openCodeHost.postMessage(JSON.stringify(data))
})
openCodeHost.onmessage = (event) => view().postMessage(JSON.parse(event.data), "*")
</script></head><body>"""
}

/** Answers a view's JSON-RPC messages, as the MCP Apps extension asks of a host. */
internal class McpAppBridge(
    private val csp: McpAppCsp,
    private val toolInput: JsonElement,
    private val toolResult: JsonElement,
    private val version: String,
    private val locale: String,
    private val theme: () -> String,
    private val call: suspend (name: String, arguments: JsonObject) -> JsonObject,
    private val read: suspend (uri: String) -> List<JsonObject>,
    private val openLink: (String) -> Unit,
    private val resize: (Int) -> Unit,
    private val post: (JsonObject) -> Unit,
) {
    suspend fun receive(message: JsonObject) {
        if (message.string("jsonrpc") != "2.0") return
        val method = message.string("method") ?: return
        val params = message["params"] as? JsonObject
        val id = (message["id"] as? JsonPrimitive)?.takeIf { it !is JsonNull }
        if (id == null) {
            if (method == "ui/notifications/initialized") {
                post(notification("ui/notifications/tool-input", buildJsonObject { put("arguments", toolInput) }))
                post(notification("ui/notifications/tool-result", toolResult))
            }
            if (method == "ui/notifications/size-changed") {
                val height = (params?.get("height") as? JsonPrimitive)?.doubleOrNull
                if (height != null && height > 0) resize(ceil(height).toInt().coerceAtMost(McpApp.MAX_HEIGHT))
            }
            return
        }
        val answer = try {
            buildJsonObject { put("result", request(method, params)) }
        } catch (error: McpAppRpcError) {
            failure(error.code, error.message)
        } catch (error: OpenCodeClientError) {
            failure(-32000, error.message)
        }
        post(JsonObject(mapOf("jsonrpc" to JsonPrimitive("2.0"), "id" to id) + answer))
    }

    fun themeChanged() {
        post(notification("ui/notifications/host-context-changed", buildJsonObject { put("theme", theme()) }))
    }

    private suspend fun request(method: String, params: JsonObject?): JsonElement {
        if (method == "ui/initialize") return initialize(params)
        if (method == "ping") return JsonObject(emptyMap())
        if (method == "tools/call") {
            val name = params?.string("name") ?: throw McpAppRpcError(-32602, "tools/call needs a tool name")
            return call(name, params["arguments"] as? JsonObject ?: JsonObject(emptyMap()))
        }
        if (method == "resources/read") {
            val uri = params?.string("uri") ?: throw McpAppRpcError(-32602, "resources/read needs a uri")
            val contents = read(uri)
            return buildJsonObject {
                putJsonArray("contents") { for (part in contents) add(JsonObject(part - "type")) }
            }
        }
        if (method == "ui/open-link") {
            val url = params?.string("url")
            if (url == null || AgentFileReference.urlScheme(url)?.lowercase() !in LINK_SCHEMES) throw McpAppRpcError(-32602, "Invalid URL")
            openLink(url)
            return JsonObject(emptyMap())
        }
        if (method == "ui/request-display-mode") return buildJsonObject { put("mode", "inline") }
        // Messages and context updates from a view would reach the model unseen.
        if (method == "ui/message" || method == "ui/update-model-context") {
            throw McpAppRpcError(-32000, "OpenCode does not accept this from MCP Apps yet")
        }
        throw McpAppRpcError(-32601, "Method not found: $method")
    }

    private fun initialize(params: JsonObject?): JsonObject = buildJsonObject {
        put("protocolVersion", params?.string("protocolVersion") ?: McpApp.PROTOCOL)
        putJsonObject("hostInfo") {
            put("name", "opencode")
            put("version", version)
        }
        putJsonObject("hostCapabilities") {
            putJsonObject("openLinks") {}
            putJsonObject("serverTools") {}
            putJsonObject("serverResources") {}
            putJsonObject("logging") {}
            putJsonObject("sandbox") {
                putJsonObject("csp") {
                    putJsonArray("connectDomains") { for (domain in csp.connectDomains) add(domain) }
                    putJsonArray("resourceDomains") { for (domain in csp.resourceDomains) add(domain) }
                    putJsonArray("frameDomains") { for (domain in csp.frameDomains) add(domain) }
                    putJsonArray("baseUriDomains") { for (domain in csp.baseUriDomains) add(domain) }
                }
                putJsonObject("permissions") {}
            }
        }
        putJsonObject("hostContext") {
            put("theme", theme())
            put("locale", locale)
            put("timeZone", ZoneId.systemDefault().id)
            put("displayMode", "inline")
            putJsonArray("availableDisplayModes") { add("inline") }
            putJsonObject("containerDimensions") { put("maxHeight", McpApp.MAX_HEIGHT) }
            put("platform", "mobile")
            putJsonObject("deviceCapabilities") {
                put("touch", true)
                put("hover", false)
            }
        }
    }

    private fun notification(method: String, params: JsonElement) = buildJsonObject {
        put("jsonrpc", "2.0")
        put("method", method)
        put("params", params)
    }

    private fun failure(code: Int, message: String) = buildJsonObject {
        putJsonObject("error") {
            put("code", code)
            put("message", message)
        }
    }
}

private val LINK_SCHEMES = setOf("http", "https", "mailto")

private class McpAppRpcError(val code: Int, override val message: String) : Exception(message)

private fun JsonObject.string(key: String): String? = (this[key] as? JsonPrimitive)?.takeIf { it.isString }?.content
