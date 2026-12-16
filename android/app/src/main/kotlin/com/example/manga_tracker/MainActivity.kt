package com.example.manga_tracker

import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Base64
import androidx.browser.customtabs.CustomTabsIntent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.BufferedReader
import java.io.File
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    companion object {
        private const val CHANNEL_NAME = "com.manga_tracker/google_auth"
        private const val AUTH_ENDPOINT = "https://accounts.google.com/o/oauth2/v2/auth"
        private const val TOKEN_ENDPOINT = "https://oauth2.googleapis.com/token"
        private const val USERINFO_ENDPOINT = "https://www.googleapis.com/oauth2/v3/userinfo"
        private const val SESSION_FILE_NAME = "google_auth_session.json"
        private const val TOKEN_EXPIRY_BUFFER_MS = 60_000L
    }

    private data class PendingAuth(
        val result: MethodChannel.Result,
        val clientId: String,
        val redirectUri: String,
        val codeVerifier: String,
        val state: String,
        val scopes: List<String>,
    )

    private data class StoredGoogleSession(
        val accessToken: String,
        val refreshToken: String?,
        val expiresAtMillis: Long,
        val email: String?,
        val displayName: String?,
        val scopes: List<String>,
    ) {
        fun isExpiringSoon(): Boolean =
            System.currentTimeMillis() >= (expiresAtMillis - TOKEN_EXPIRY_BUFFER_MS)

        fun toFlutterPayload(): Map<String, Any?> = mapOf(
            "accessToken" to accessToken,
            "email" to email,
            "displayName" to displayName,
        )

        fun toJson(): JSONObject = JSONObject().apply {
            put("accessToken", accessToken)
            if (refreshToken != null) put("refreshToken", refreshToken)
            put("expiresAtMillis", expiresAtMillis)
            if (email != null) put("email", email)
            if (displayName != null) put("displayName", displayName)
            put("scopes", JSONArray(scopes))
        }

        companion object {
            fun fromJson(json: JSONObject): StoredGoogleSession? {
                val accessToken = json.optString("accessToken", "")
                if (accessToken.isBlank()) return null
                val refreshToken = json.optString("refreshToken", "").takeIf { it.isNotBlank() }
                val expiresAtMillis = json.optLong("expiresAtMillis", 0L)
                val email = json.optString("email", "").takeIf { it.isNotBlank() }
                val displayName = json.optString("displayName", "").takeIf { it.isNotBlank() }
                val scopesArr = json.optJSONArray("scopes")
                val scopes = mutableListOf<String>()
                if (scopesArr != null) {
                    for (i in 0 until scopesArr.length()) {
                        scopesArr.optString(i)?.takeIf { it.isNotBlank() }?.let { scopes.add(it) }
                    }
                }
                return StoredGoogleSession(
                    accessToken = accessToken,
                    refreshToken = refreshToken,
                    expiresAtMillis = expiresAtMillis,
                    email = email,
                    displayName = displayName,
                    scopes = scopes,
                )
            }
        }
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor: ExecutorService = Executors.newSingleThreadExecutor()

    private var pendingAuth: PendingAuth? = null
    private var authBrowserLaunched = false
    private var authBrowserDidPause = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL_NAME)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "signIn" -> handleSignIn(call, result)
                    "signInSilently" -> handleSignInSilently(call, result)
                    "getAccessToken" -> handleGetAccessToken(result)
                    "signOut" -> handleSignOut(result)
                    else -> result.notImplemented()
                }
            }
    }

    override fun onPause() {
        super.onPause()
        if (authBrowserLaunched && pendingAuth != null) {
            authBrowserDidPause = true
        }
    }

    override fun onResume() {
        super.onResume()
        if (authBrowserLaunched && authBrowserDidPause && pendingAuth != null) {
            val capturedPending = pendingAuth
            mainHandler.postDelayed({
                if (pendingAuth === capturedPending && capturedPending != null) {
                    pendingAuth = null
                    authBrowserLaunched = false
                    authBrowserDidPause = false
                    capturedPending.result.success(null)
                }
            }, 350L)
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleOAuthRedirectIfMatching(intent)
    }

    override fun onDestroy() {
        super.onDestroy()
        executor.shutdownNow()
    }

    private fun oauthClientId(): String = getString(R.string.google_oauth_client_id).trim()

    private fun oauthRedirectScheme(): String = getString(R.string.google_oauth_redirect_scheme).trim()

    private fun sessionFile(): File = File(filesDir, SESSION_FILE_NAME)

    private fun loadSession(): StoredGoogleSession? {
        val file = sessionFile()
        if (!file.exists()) return null
        return try {
            val raw = file.readText(Charsets.UTF_8)
            StoredGoogleSession.fromJson(JSONObject(raw))
        } catch (_: Exception) {
            null
        }
    }

    private fun saveSession(session: StoredGoogleSession) {
        sessionFile().writeText(session.toJson().toString(), Charsets.UTF_8)
    }

    private fun clearSession() {
        val file = sessionFile()
        if (file.exists()) {
            file.delete()
        }
    }

    private fun extractScopes(call: MethodCall): List<String> {
        val rawScopes = call.argument<List<*>>("scopes") ?: emptyList<Any>()
        val result = linkedSetOf("openid", "email", "profile")
        for (item in rawScopes) {
            val s = item?.toString()?.trim()
            if (!s.isNullOrEmpty()) result.add(s)
        }
        return result.toList()
    }

    private fun handleSignIn(call: MethodCall, result: MethodChannel.Result) {
        val clientId = oauthClientId()
        val redirectScheme = oauthRedirectScheme()
        if (clientId.isBlank() || redirectScheme.isBlank()) {
            result.error(
                "MISSING_CONFIG",
                "Google OAuth client ID is missing. Place google-services.json in android/app/ and rebuild.",
                null,
            )
            return
        }

        pendingAuth?.let { previous ->
            pendingAuth = null
            authBrowserLaunched = false
            authBrowserDidPause = false
            previous.result.success(null)
        }

        val scopes = extractScopes(call)
        val redirectUri = "$redirectScheme:/oauth2redirect"
        val codeVerifier = generateRandomBase64Url(32)
        val codeChallenge = sha256Base64Url(codeVerifier)
        val state = generateRandomBase64Url(16)

        val authUri = Uri.parse(AUTH_ENDPOINT).buildUpon()
            .appendQueryParameter("client_id", clientId)
            .appendQueryParameter("redirect_uri", redirectUri)
            .appendQueryParameter("response_type", "code")
            .appendQueryParameter("scope", scopes.joinToString(" "))
            .appendQueryParameter("code_challenge", codeChallenge)
            .appendQueryParameter("code_challenge_method", "S256")
            .appendQueryParameter("state", state)
            .appendQueryParameter("access_type", "offline")
            .appendQueryParameter("prompt", "consent select_account")
            .build()

        pendingAuth = PendingAuth(
            result = result,
            clientId = clientId,
            redirectUri = redirectUri,
            codeVerifier = codeVerifier,
            state = state,
            scopes = scopes,
        )
        authBrowserLaunched = true
        authBrowserDidPause = false

        try {
            val customTabsIntent = CustomTabsIntent.Builder()
                .setShowTitle(true)
                .build()
            customTabsIntent.launchUrl(this, authUri)
        } catch (_: Exception) {
            try {
                startActivity(Intent(Intent.ACTION_VIEW, authUri))
            } catch (e: Exception) {
                pendingAuth = null
                authBrowserLaunched = false
                authBrowserDidPause = false
                result.error("BROWSER_ERROR", "Unable to open browser for Google Sign-In: ${e.message}", null)
            }
        }
    }

    private fun handleOAuthRedirectIfMatching(intent: Intent) {
        val data = intent.data ?: return
        val expectedScheme = oauthRedirectScheme()
        if (expectedScheme.isBlank() || !data.scheme.equals(expectedScheme, ignoreCase = true)) {
            return
        }

        val pending = pendingAuth ?: return
        pendingAuth = null
        authBrowserLaunched = false
        authBrowserDidPause = false

        val error = data.getQueryParameter("error")
        if (!error.isNullOrBlank()) {
            if (error == "access_denied") {
                pending.result.success(null)
            } else {
                val description = data.getQueryParameter("error_description") ?: error
                pending.result.error("OAUTH_ERROR", "Google Sign-In failed: $description", null)
            }
            return
        }

        val returnedState = data.getQueryParameter("state")
        if (returnedState != pending.state) {
            pending.result.error("STATE_MISMATCH", "OAuth state mismatch. Please try signing in again.", null)
            return
        }

        val code = data.getQueryParameter("code")
        if (code.isNullOrBlank()) {
            pending.result.error("MISSING_CODE", "Authorization code missing from Google redirect.", null)
            return
        }

        executor.execute {
            try {
                val tokenResponse = postForm(
                    TOKEN_ENDPOINT,
                    mapOf(
                        "client_id" to pending.clientId,
                        "code" to code,
                        "code_verifier" to pending.codeVerifier,
                        "redirect_uri" to pending.redirectUri,
                        "grant_type" to "authorization_code",
                    ),
                )

                val accessToken = tokenResponse.optString("access_token", "")
                if (accessToken.isBlank()) {
                    throw IllegalStateException("No access_token returned by Google.")
                }
                val refreshToken = tokenResponse.optString("refresh_token", "").takeIf { it.isNotBlank() }
                val expiresInSec = tokenResponse.optLong("expires_in", 3600L)
                val expiresAtMillis = System.currentTimeMillis() + (expiresInSec * 1000L)

                val userInfo = fetchUserInfo(accessToken)
                val session = StoredGoogleSession(
                    accessToken = accessToken,
                    refreshToken = refreshToken,
                    expiresAtMillis = expiresAtMillis,
                    email = userInfo?.first,
                    displayName = userInfo?.second,
                    scopes = pending.scopes,
                )
                saveSession(session)

                mainHandler.post {
                    pending.result.success(session.toFlutterPayload())
                }
            } catch (e: Exception) {
                mainHandler.post {
                    pending.result.error("TOKEN_EXCHANGE_FAILED", e.message ?: "Token exchange failed.", null)
                }
            }
        }
    }

    private fun handleSignInSilently(call: MethodCall, result: MethodChannel.Result) {
        val requestedScopes = extractScopes(call)
        val clientId = oauthClientId()
        executor.execute {
            try {
                val session = loadSession()
                if (session == null) {
                    mainHandler.post { result.success(null) }
                    return@execute
                }
                val hasAllScopes = requestedScopes.all { session.scopes.contains(it) }
                if (!hasAllScopes) {
                    mainHandler.post { result.success(null) }
                    return@execute
                }
                val validSession = ensureValidSession(session, clientId)
                mainHandler.post { result.success(validSession?.toFlutterPayload()) }
            } catch (_: Exception) {
                mainHandler.post { result.success(null) }
            }
        }
    }

    private fun handleGetAccessToken(result: MethodChannel.Result) {
        val clientId = oauthClientId()
        executor.execute {
            try {
                val session = loadSession()
                if (session == null) {
                    mainHandler.post { result.success(null) }
                    return@execute
                }
                val validSession = ensureValidSession(session, clientId)
                mainHandler.post { result.success(validSession?.accessToken) }
            } catch (_: Exception) {
                mainHandler.post { result.success(null) }
            }
        }
    }

    private fun handleSignOut(result: MethodChannel.Result) {
        executor.execute {
            clearSession()
            mainHandler.post { result.success(true) }
        }
    }

    private fun ensureValidSession(session: StoredGoogleSession, clientId: String): StoredGoogleSession? {
        if (!session.isExpiringSoon()) {
            return session
        }
        val refreshToken = session.refreshToken ?: return null
        if (clientId.isBlank()) return null

        return try {
            val tokenResponse = postForm(
                TOKEN_ENDPOINT,
                mapOf(
                    "client_id" to clientId,
                    "refresh_token" to refreshToken,
                    "grant_type" to "refresh_token",
                ),
            )
            val newAccessToken = tokenResponse.optString("access_token", "")
            if (newAccessToken.isBlank()) {
                clearSession()
                return null
            }
            val expiresInSec = tokenResponse.optLong("expires_in", 3600L)
            val updated = session.copy(
                accessToken = newAccessToken,
                expiresAtMillis = System.currentTimeMillis() + (expiresInSec * 1000L),
            )
            saveSession(updated)
            updated
        } catch (_: Exception) {
            null
        }
    }

    private fun postForm(endpoint: String, params: Map<String, String>): JSONObject {
        val connection = (URL(endpoint).openConnection() as HttpURLConnection).apply {
            requestMethod = "POST"
            doOutput = true
            connectTimeout = 15_000
            readTimeout = 15_000
            setRequestProperty("Content-Type", "application/x-www-form-urlencoded; charset=UTF-8")
        }

        val body = params.entries.joinToString("&") { (k, v) ->
            "${URLEncoder.encode(k, "UTF-8")}=${URLEncoder.encode(v, "UTF-8")}"
        }

        OutputStreamWriter(connection.outputStream, Charsets.UTF_8).use { writer ->
            writer.write(body)
            writer.flush()
        }

        val statusCode = connection.responseCode
        val stream = if (statusCode in 200..299) connection.inputStream else connection.errorStream
        val responseText = stream?.use { input ->
            BufferedReader(InputStreamReader(input, Charsets.UTF_8)).readText()
        } ?: ""
        connection.disconnect()

        if (statusCode !in 200..299) {
            throw IllegalStateException("OAuth token endpoint returned $statusCode: $responseText")
        }
        return JSONObject(responseText)
    }

    private fun fetchUserInfo(accessToken: String): Pair<String?, String?>? {
        return try {
            val connection = (URL(USERINFO_ENDPOINT).openConnection() as HttpURLConnection).apply {
                requestMethod = "GET"
                connectTimeout = 10_000
                readTimeout = 10_000
                setRequestProperty("Authorization", "Bearer $accessToken")
            }
            val statusCode = connection.responseCode
            val text = if (statusCode in 200..299) {
                connection.inputStream.use { BufferedReader(InputStreamReader(it, Charsets.UTF_8)).readText() }
            } else {
                ""
            }
            connection.disconnect()
            if (text.isBlank()) return null
            val json = JSONObject(text)
            val email = json.optString("email", "").takeIf { it.isNotBlank() }
            val name = json.optString("name", "").takeIf { it.isNotBlank() }
            Pair(email, name)
        } catch (_: Exception) {
            null
        }
    }

    private fun generateRandomBase64Url(numBytes: Int): String {
        val bytes = ByteArray(numBytes)
        SecureRandom().nextBytes(bytes)
        return Base64.encodeToString(bytes, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
    }

    private fun sha256Base64Url(input: String): String {
        val digest = MessageDigest.getInstance("SHA-256").digest(input.toByteArray(Charsets.US_ASCII))
        return Base64.encodeToString(digest, Base64.URL_SAFE or Base64.NO_WRAP or Base64.NO_PADDING)
    }
}
