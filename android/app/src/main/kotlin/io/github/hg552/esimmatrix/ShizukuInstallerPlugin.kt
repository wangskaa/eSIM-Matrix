package io.github.hg552.esimmatrix

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.util.Log
import androidx.annotation.RequiresApi
import androidx.core.content.FileProvider
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import rikka.shizuku.Shizuku
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.Executors

/**
 * Installs Shizuku on request, without carrying its APK in this build.
 *
 * Shizuku is a separate app; nothing here can merge it into this one. QRTR and
 * SE HAL reach the card through a process the `shell` user owns, and Shizuku is
 * what runs that process on a phone without root. Without it both reader types
 * have nothing to talk to.
 *
 * Nothing is downloaded until the user asks for it, and what is downloaded goes
 * straight to the system installer for confirmation — this app never installs
 * anything silently and carries no copy of Shizuku in its own package.
 */
class ShizukuInstallerPlugin :
    FlutterPlugin, MethodChannel.MethodCallHandler, ActivityAware {

    private var channel: MethodChannel? = null
    @Volatile
    private var context: Context? = null
    @Volatile
    private var activity: android.app.Activity? = null

    private val worker = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "shizuku-installer").apply { isDaemon = true }
    }
    private val main = android.os.Handler(android.os.Looper.getMainLooper())

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel =
            MethodChannel(binding.binaryMessenger, CHANNEL).also {
                it.setMethodCallHandler(this)
            }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        context = null
        worker.shutdown()
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
    }

    override fun onDetachedFromActivityForConfigChanges() {
        activity = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        activity = binding.activity
    }

    override fun onDetachedFromActivity() {
        activity = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val ctx = context ?: return result.error("NO_CONTEXT", "plugin not attached", null)
        when (call.method) {
            "status" -> result.success(status(ctx))
            "install" -> install(ctx, result)
            "installAppUpdate" -> installAppUpdate(ctx, call, result)
            "allowInstall" -> allowInstall(ctx, result)
            "launch" -> result.success(launchShizuku(ctx))
            else -> result.notImplemented()
        }
    }

    private fun status(ctx: Context): Map<String, Any?> {
        val info = packageInfo(ctx)
        var running = false
        try {
            running = Shizuku.pingBinder()
        } catch (_: Throwable) {
            // Absent or its binder is gone; both mean "not running".
        }
        return mapOf(
            "installed" to (info != null),
            "versionName" to info?.versionName,
            "running" to running,
            "canInstall" to canInstall(ctx),
            "starterCommand" to if (info != null) starterCommand(info) else null,
        )
    }

    @Suppress("DEPRECATION")
    private fun packageInfo(ctx: Context): android.content.pm.PackageInfo? =
        try {
            ctx.packageManager.getPackageInfo(SHIZUKU_PACKAGE, 0)
        } catch (_: Throwable) {
            null
        }

    private fun canInstall(ctx: Context): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            ctx.packageManager.canRequestPackageInstalls()
        } else {
            true
        }

    /**
     * Shizuku's starter is a shared object inside its APK, which `adb shell` can
     * execute directly. Naming the resolved path is the whole instruction.
     */
    private fun starterCommand(info: android.content.pm.PackageInfo): String? {
        val dir = info.applicationInfo?.nativeLibraryDir ?: return null
        val starter = File(dir, "libshizuku.so")
        return if (starter.exists()) "adb shell ${starter.absolutePath}" else null
    }

    /**
     * Downloads Shizuku's APK on demand and hands it to the system installer.
     *
     * Runs off the main thread because it is a network round trip; the Flutter
     * call answers once the installer is on screen, or with the reason it is
     * not.
     */
    private fun install(ctx: Context, result: MethodChannel.Result) {
        if (packageInfo(ctx) != null) {
            // Upgrading an installed Shizuku is not this button's job.
            main.post { result.success("already_installed") }
            return
        }
        if (!canInstall(ctx)) {
            // The system drops an install intent from a disallowed app without
            // saying so, so open the switch instead of pretending it worked.
            allowInstall(ctx, result)
            return
        }

        worker.execute {
            var launched: String? = null
            var failure: Throwable? = null
            try {
                launched = openInstaller(ctx, download(ctx))
            } catch (e: Throwable) {
                Log.e(TAG, "could not install Shizuku", e)
                failure = e
            }
            val done = launched
            val cause = failure
            main.post {
                if (done != null) {
                    result.success(done)
                } else {
                    result.error(
                        "INSTALL_FAILED",
                        cause?.message ?: "download failed",
                        null,
                    )
                }
            }
        }
    }

    /**
     * Downloads an eSIM-Matrix release APK over HTTPS from an allowed GitHub
     * host, verifies its exact SHA-256 file digest and package signers against
     * the currently installed app, and hands it to the system installer.
     */
    private fun installAppUpdate(
        ctx: Context,
        call: MethodCall,
        result: MethodChannel.Result,
    ) {
        val downloadUrl = call.argument<String>("downloadUrl")?.trim()
        val expectedSha256 = call.argument<String>("sha256")?.trim()?.lowercase()
        val configuredFeedUrl = call.argument<String>("feedUrl")?.trim()
        val fallbackDownloadUrl = call.argument<String>("fallbackDownloadUrl")?.trim()
        val fallbackFeedUrl = call.argument<String>("fallbackFeedUrl")?.trim()
        if (!ShizukuDownload.isAllowedAppUpdateUrl(downloadUrl, configuredFeedUrl)) {
            result.error("UNTRUSTED_URL", "Update URL is not an allowed HTTPS release asset", null)
            return
        }
        if (!ShizukuDownload.isValidSha256Hex(expectedSha256)) {
            result.error("INVALID_SHA256", "Valid 64-hex SHA-256 digest is required", null)
            return
        }
        if (!canInstall(ctx)) {
            allowInstall(ctx, result)
            return
        }
        val candidates = mutableListOf<Pair<String, String?>>()
        candidates.add(downloadUrl!! to configuredFeedUrl)
        if (!fallbackDownloadUrl.isNullOrEmpty() &&
            fallbackDownloadUrl != downloadUrl &&
            ShizukuDownload.isAllowedAppUpdateUrl(fallbackDownloadUrl, fallbackFeedUrl)
        ) {
            candidates.add(fallbackDownloadUrl to fallbackFeedUrl)
        }
        val pinnedSha256 = expectedSha256!!
        worker.execute {
            var launched: String? = null
            var errorCode = "UPDATE_INSTALL_FAILED"
            var failure: Throwable? = null
            val dir = File(ctx.cacheDir, "app_updates").apply { mkdirs() }
            val finalTarget = File(dir, "esim-matrix-${pinnedSha256.take(16)}.apk")
            pruneStaleUpdateFiles(dir, keepName = finalTarget.name)
            for ((candidateUrl, candidateFeedUrl) in candidates) {
                val stagingTmp = File(dir, "download-${System.nanoTime()}.tmp")
                var candidateErrorCode = "UPDATE_INSTALL_FAILED"
                try {
                    fetch(
                        url = candidateUrl,
                        target = stagingTmp,
                        maxBytes = ShizukuDownload.MAX_APP_UPDATE_APK_BYTES,
                        urlValidator = { hop ->
                            ShizukuDownload.isAllowedAppUpdateRedirectUrl(hop, candidateFeedUrl)
                        },
                    )
                    if (!ShizukuDownload.isPlausibleAppUpdateApk(stagingTmp.length())) {
                        candidateErrorCode = "INVALID_APK_SIZE"
                        throw IllegalStateException(
                            "downloaded body is ${stagingTmp.length()} bytes, not a valid update APK",
                        )
                    }
                    val actualSha256 = fileSha256(stagingTmp)
                    if (actualSha256 != pinnedSha256) {
                        candidateErrorCode = "SHA256_MISMATCH"
                        throw IllegalStateException(
                            "APK SHA-256 mismatch (expected $pinnedSha256, got $actualSha256)",
                        )
                    }
                    val installedInfo = readInstalledPackageInfo(ctx)
                    val archiveInfo = readArchivePackageInfo(ctx, stagingTmp)
                    val identityError =
                        ShizukuDownload.verifyAppUpdateArchiveIdentity(
                            expectedPackageName = ctx.packageName,
                            installedVersionCode = installedInfo?.let(::versionCodeCompat) ?: Long.MAX_VALUE,
                            installedSigners = installedInfo?.let(::extractPackageSignersSha256).orEmpty(),
                            archivePackageName = archiveInfo?.packageName,
                            archiveVersionCode = archiveInfo?.let(::versionCodeCompat),
                            archiveSigners = archiveInfo?.let(::extractPackageSignersSha256).orEmpty(),
                        )
                    if (identityError != null) {
                        candidateErrorCode = identityError
                        throw IllegalStateException(
                            "Downloaded update APK failed identity verification ($identityError)",
                        )
                    }
                    // Content-addressed promote: never overwrite an already-verified file
                    // whose FileProvider URI may currently be open in PackageInstaller.
                    if (finalTarget.exists() && runCatching { fileSha256(finalTarget) }.getOrNull() == pinnedSha256) {
                        stagingTmp.delete()
                    } else {
                        if (finalTarget.exists()) {
                            finalTarget.setWritable(true)
                            finalTarget.delete()
                        }
                        if (!stagingTmp.renameTo(finalTarget)) {
                            stagingTmp.copyTo(finalTarget, overwrite = true)
                            stagingTmp.delete()
                        }
                        runCatching { finalTarget.setReadOnly() }
                    }
                    launched = openInstaller(ctx, finalTarget)
                    failure = null
                    break
                } catch (e: Throwable) {
                    stagingTmp.delete()
                    Log.e(TAG, "Verified app update download/install failed ($candidateErrorCode) for $candidateUrl", e)
                    errorCode = candidateErrorCode
                    failure = e
                } finally {
                    if (stagingTmp.exists()) {
                        stagingTmp.delete()
                    }
                }
            }
            val done = launched
            val code = errorCode
            val cause = failure
            main.post {
                if (done != null) {
                    result.success(done)
                } else {
                    result.error(code, cause?.message ?: code, null)
                }
            }
        }
    }

    private fun download(ctx: Context): File {
        val dir = File(ctx.cacheDir, "shizuku").apply { mkdirs() }
        val finalTarget = File(dir, "shizuku-${ShizukuDownload.SIGNER_SHA256.take(16)}.apk")
        pruneStaleUpdateFiles(dir, keepName = finalTarget.name)
        if (finalTarget.exists() &&
            ShizukuDownload.isPlausibleApk(finalTarget.length()) &&
            signerSha256(ctx, finalTarget) == ShizukuDownload.SIGNER_SHA256
        ) {
            return finalTarget
        }

        var lastError: Throwable? = null
        for (url in candidateUrls()) {
            val stagingTmp = File(dir, "shizuku-${System.nanoTime()}.tmp")
            try {
                fetch(url, stagingTmp)
                if (!ShizukuDownload.isPlausibleApk(stagingTmp.length())) {
                    throw IllegalStateException(
                        "downloaded body is ${stagingTmp.length()} bytes, not an APK",
                    )
                }
                // Size is not identity: anyone who can steer the download can serve a
                // large file. Only Rikka's signer makes these bytes Shizuku.
                val signer = signerSha256(ctx, stagingTmp)
                if (signer != ShizukuDownload.SIGNER_SHA256) {
                    throw IllegalStateException(
                        "downloaded APK is signed by $signer, not Shizuku's release key",
                    )
                }
                if (finalTarget.exists()) {
                    finalTarget.setWritable(true)
                    finalTarget.delete()
                }
                if (!stagingTmp.renameTo(finalTarget)) {
                    stagingTmp.copyTo(finalTarget, overwrite = true)
                    stagingTmp.delete()
                }
                runCatching { finalTarget.setReadOnly() }
                Log.i(TAG, "downloaded Shizuku from $url (${finalTarget.length()} bytes)")
                return finalTarget
            } catch (e: Throwable) {
                lastError = e
                Log.w(TAG, "Shizuku download failed from $url", e)
                stagingTmp.delete()
            } finally {
                if (stagingTmp.exists()) {
                    stagingTmp.delete()
                }
            }
        }
        throw lastError ?: IllegalStateException("no download source available")
    }

    /** Certificate SHA-256 of Shizuku APK's first signer, or null when invalid/unreadable. */
    private fun signerSha256(ctx: Context, apk: File): String? {
        val info = readArchivePackageInfo(ctx, apk) ?: return null
        if (info.packageName != SHIZUKU_PACKAGE) {
            Log.w(TAG, "Refusing Shizuku archive with unexpected package name: ${info.packageName}")
            return null
        }
        return extractPackageSignersSha256(info).firstOrNull()
    }

    @Suppress("DEPRECATION")
    private fun signingPackageFlags(): Int =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            android.content.pm.PackageManager.GET_SIGNING_CERTIFICATES
        } else {
            android.content.pm.PackageManager.GET_SIGNATURES
        }

    @Suppress("DEPRECATION")
    private fun versionCodeCompat(info: android.content.pm.PackageInfo): Long =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.longVersionCode
        } else {
            info.versionCode.toLong()
        }

    @Suppress("DEPRECATION")
    private fun readArchivePackageInfo(
        ctx: Context,
        apk: File,
    ): android.content.pm.PackageInfo? =
        try {
            ctx.packageManager.getPackageArchiveInfo(apk.absolutePath, signingPackageFlags())
        } catch (e: Throwable) {
            Log.w(TAG, "could not read the downloaded APK's package info", e)
            null
        }

    @Suppress("DEPRECATION")
    private fun readInstalledPackageInfo(ctx: Context): android.content.pm.PackageInfo? =
        try {
            ctx.packageManager.getPackageInfo(ctx.packageName, signingPackageFlags())
        } catch (e: Throwable) {
            Log.w(TAG, "could not read installed package info", e)
            null
        }

    @Suppress("DEPRECATION")
    private fun extractPackageSignersSha256(info: android.content.pm.PackageInfo): Set<String> {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            return extractSigningDigests(info.signingInfo)
        }
        return info.signatures
            ?.map { digest("SHA-256", it.toByteArray()) }
            ?.toSet()
            .orEmpty()
    }

    @RequiresApi(Build.VERSION_CODES.P)
    private fun extractSigningDigests(
        signing: android.content.pm.SigningInfo?,
    ): Set<String> {
        if (signing == null) return emptySet()
        val activeSigners = signing.apkContentsSigners
        val signers =
            if (!activeSigners.isNullOrEmpty()) {
                activeSigners
            } else {
                signing.signingCertificateHistory
            }
        return signers
            ?.map { digest("SHA-256", it.toByteArray()) }
            ?.toSet()
            .orEmpty()
    }

    private fun pruneStaleUpdateFiles(dir: File, keepName: String) {
        val now = System.currentTimeMillis()
        dir.listFiles()?.forEach { candidate ->
            if (candidate.name == keepName) return@forEach
            val ageMs = now - candidate.lastModified()
            val expired =
                (candidate.name.endsWith(".tmp") && ageMs > STALE_TMP_TTL_MS) ||
                    (candidate.name.endsWith(".apk") && ageMs > STALE_APK_TTL_MS)
            if (expired) {
                runCatching {
                    candidate.setWritable(true)
                    candidate.delete()
                }
            }
        }
    }

    private fun fileSha256(file: File): String {
        val md = java.security.MessageDigest.getInstance("SHA-256")
        file.inputStream().use { input ->
            val buffer = ByteArray(64 * 1024)
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                md.update(buffer, 0, read)
            }
        }
        return md.digest().joinToString("") { "%02x".format(it) }
    }

    private fun digest(algorithm: String, bytes: ByteArray): String =
        java.security.MessageDigest.getInstance(algorithm)
            .digest(bytes)
            .joinToString("") { "%02x".format(it) }

    private fun candidateUrls(): List<String> {
        val latest =
            try {
                resolveLatestApkUrl()
            } catch (e: Throwable) {
                Log.w(TAG, "could not ask GitHub for the latest Shizuku release", e)
                null
            }
        return ShizukuDownload.candidateUrls(latest)
    }

    private fun resolveLatestApkUrl(): String? {
        val connection =
            (URL(ShizukuDownload.LATEST_RELEASE_API).openConnection() as HttpURLConnection)
                .apply {
                    instanceFollowRedirects = false
                    connectTimeout = 15000
                    readTimeout = 20000
                    setRequestProperty("Accept", "application/vnd.github+json")
                    setRequestProperty("User-Agent", "eSIM-Matrix")
                }
        try {
            if (connection.responseCode != 200) return null
            val announced = connection.contentLengthLong
            if (announced > MAX_RELEASE_JSON_BYTES) return null
            val out = java.io.ByteArrayOutputStream()
            connection.inputStream.use { input ->
                val buffer = ByteArray(8 * 1024)
                while (true) {
                    val read = input.read(buffer)
                    if (read < 0) break
                    if (out.size() + read > MAX_RELEASE_JSON_BYTES) {
                        return null
                    }
                    out.write(buffer, 0, read)
                }
            }
            val body = String(out.toByteArray(), Charsets.UTF_8)
            return ShizukuDownload.apkUrlFromReleaseJson(body)
        } finally {
            connection.disconnect()
        }
    }

    private fun fetch(
        url: String,
        target: File,
        maxBytes: Long = ShizukuDownload.MAX_APK_BYTES,
        urlValidator: (String?) -> Boolean = ShizukuDownload::isAllowedDownloadUrl,
    ) {
        var current = url
        var hops = 0
        while (true) {
            // Applied to every hop: instanceFollowRedirects would carry the first
            // request's HTTPS decision over to a host we never agreed to talk to.
            if (!urlValidator(current)) {
                throw IllegalStateException("refusing to download from $current")
            }
            val connection =
                (URL(current).openConnection() as HttpURLConnection).apply {
                    instanceFollowRedirects = false
                    connectTimeout = 15000
                    readTimeout = 60000
                    setRequestProperty("User-Agent", "eSIM-Matrix")
                }
            try {
                val code = connection.responseCode
                if (code in 300..399) {
                    val location =
                        connection.getHeaderField("Location")
                            ?: throw IllegalStateException("HTTP $code without a Location")
                    current = URL(URL(current), location).toString()
                    if (++hops > MAX_REDIRECTS) {
                        throw IllegalStateException("more than $MAX_REDIRECTS redirects")
                    }
                    continue
                }
                if (code !in 200..299) throw IllegalStateException("HTTP $code from $current")

                val announced = connection.contentLengthLong
                if (announced > maxBytes) {
                    throw IllegalStateException("server announced $announced bytes")
                }
                var written = 0L
                connection.inputStream.use { input ->
                    target.outputStream().use { output ->
                        val buffer = ByteArray(64 * 1024)
                        while (true) {
                            val read = input.read(buffer)
                            if (read < 0) break
                            written += read
                            if (written > maxBytes) {
                                throw IllegalStateException("download exceeded the size cap")
                            }
                            output.write(buffer, 0, read)
                        }
                    }
                }
                return
            } finally {
                connection.disconnect()
            }
        }
    }

    private fun openInstaller(ctx: Context, apk: File): String {
        val hostActivity = activity
        val uri = FileProvider.getUriForFile(ctx, "${ctx.packageName}.shizuku_install", apk)
        val intent =
            Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                if (hostActivity == null) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
        // Never emit an implicit VIEW with FLAG_GRANT_READ_URI_PERMISSION: only a
        // platform/system package installer (FLAG_SYSTEM) is allowed to receive it.
        val installerPkg = systemInstaller(ctx, intent)
            ?: throw IllegalStateException("no system package installer available")
        intent.setPackage(installerPkg)
        try {
            (hostActivity ?: ctx).startActivity(intent)
            return "installer_opened"
        } catch (e: ActivityNotFoundException) {
            throw IllegalStateException("no package installer answered", e)
        }
    }

    /** Resolves a genuine system-image package installer for [baseIntent], or null. */
    @Suppress("DEPRECATION")
    private fun systemInstaller(ctx: Context, baseIntent: Intent): String? {
        val pm = ctx.packageManager
        val systemFlags = ApplicationInfo.FLAG_SYSTEM or ApplicationInfo.FLAG_UPDATED_SYSTEM_APP
        val resolvedSystemPkgs =
            runCatching {
                pm.queryIntentActivities(baseIntent, 0)
                    .mapNotNull { info ->
                        val appInfo = info.activityInfo?.applicationInfo ?: return@mapNotNull null
                        if ((appInfo.flags and systemFlags) != 0) appInfo.packageName else null
                    }
                    .distinct()
            }.getOrDefault(emptyList())
        for (preferred in INSTALLER_PACKAGES) {
            if (preferred in resolvedSystemPkgs) return preferred
        }
        if (resolvedSystemPkgs.isNotEmpty()) {
            return resolvedSystemPkgs.first()
        }
        return INSTALLER_PACKAGES.firstOrNull { pkg ->
            try {
                val appInfo = pm.getApplicationInfo(pkg, 0)
                (appInfo.flags and systemFlags) != 0
            } catch (_: Throwable) {
                false
            }
        }
    }

    private fun allowInstall(ctx: Context, result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
            return result.success("not_needed")
        }
        openUnknownSourcesSettings(ctx, result)
    }

    @RequiresApi(Build.VERSION_CODES.O)
    private fun openUnknownSourcesSettings(ctx: Context, result: MethodChannel.Result) {
        val intent =
            Intent(
                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:${ctx.packageName}"),
                )
                .also { if (activity == null) it.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK) }
        try {
            (activity ?: ctx).startActivity(intent)
            result.success("settings_opened")
        } catch (e: Throwable) {
            Log.e(TAG, "could not open the unknown-sources switch", e)
            result.error("NO_SETTINGS", e.message, null)
        }
    }

    private fun launchShizuku(ctx: Context): Boolean {
        val intent =
            ctx.packageManager.getLaunchIntentForPackage(SHIZUKU_PACKAGE) ?: return false
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        return try {
            ctx.startActivity(intent)
            true
        } catch (e: Throwable) {
            Log.e(TAG, "could not open Shizuku", e)
            false
        }
    }

    private companion object {
        private const val TAG = "ShizukuInstaller"
        private const val CHANNEL = "ee.nekoko.shizuku_installer"
        private const val SHIZUKU_PACKAGE = "moe.shizuku.privileged.api"

        /** The platform package installers, most specific first. */
        private val INSTALLER_PACKAGES =
            listOf(
                "com.google.android.packageinstaller",
                "com.android.packageinstaller",
            )

        private const val MAX_REDIRECTS = 5
        private const val MAX_RELEASE_JSON_BYTES = 256 * 1024L
        private const val STALE_TMP_TTL_MS = 10 * 60 * 1000L
        private const val STALE_APK_TTL_MS = 60 * 60 * 1000L
    }
}
