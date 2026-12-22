package io.github.hg552.esimmatrix

import org.json.JSONObject

/**
 * The decisions behind fetching Shizuku's installer, kept free of Android and
 * of the network so they can be tested as plain JVM code.
 *
 * Everything here is a trust decision: the bytes this resolves are handed to
 * the package installer. GitHub's release JSON is therefore only allowed to
 * name hosts we expect, and the result is still checked against a pinned signer
 * before it is offered for install.
 */
internal object ShizukuDownload {
    const val LATEST_RELEASE_API =
        "https://api.github.com/repos/RikkaApps/Shizuku/releases/latest"

    /** Last known good build; follows upstream only when someone bumps it. */
    const val PINNED_APK_URL =
        "https://github.com/RikkaApps/Shizuku/releases/download/v13.6.0/" +
            "shizuku-v13.6.0.r1086.2650830c-release.apk"

    /**
     * Certificate SHA-256 of Rikka's release signer
     * (`CN=Rikka`, SHA-1 `2900b8e762737549d63c41056906b5cdaeef6e18`).
     * A downloaded APK that does not carry this signer is not Shizuku.
     */
    const val SIGNER_SHA256 =
        "268b5590e868fb08bae7e0ac413564cd1ff88f5ccff74af9dbd0dc918e30db30"

    /** Hosts the release metadata may point at, and that redirects may reach. */
    val ALLOWED_HOSTS: Set<String> =
        setOf(
            "github.com",
            "objects.githubusercontent.com",
            "release-assets.githubusercontent.com",
        )

    /** A downloaded body this small is an error page, not an installer. */
    const val MIN_APK_BYTES = 500_000L

    /** Nothing legitimate is this large; stop rather than fill the data partition. */
    const val MAX_APK_BYTES = 40_000_000L

    /** Upper bound for full eSIM-Matrix update APKs (Flutter + Rust + assets). */
    const val MAX_APP_UPDATE_APK_BYTES = 160_000_000L

    private const val DEFAULT_APP_UPDATE_REPO_PREFIX = "/wangskaa/esim-matrix/"

    private val CDN_REDIRECT_HOSTS: Set<String> =
        setOf(
            "objects.githubusercontent.com",
            "release-assets.githubusercontent.com",
        )

    private data class TrustedUpdateSource(
        val githubRepoPrefix: String?,
        val customHost: String?,
    )

    private fun resolveTrustedUpdateSource(configuredFeedUrl: String?): TrustedUpdateSource {
        val (feedHost, feedPath) = extractHostAndPath(configuredFeedUrl)
            ?: return TrustedUpdateSource(
                githubRepoPrefix = DEFAULT_APP_UPDATE_REPO_PREFIX,
                customHost = null,
            )
        if (hasTraversalSegment(feedPath)) {
            return TrustedUpdateSource(
                githubRepoPrefix = DEFAULT_APP_UPDATE_REPO_PREFIX,
                customHost = null,
            )
        }
        if (feedHost == "github.com" || feedHost == "raw.githubusercontent.com") {
            val segments = feedPath.split('/').filter { it.isNotEmpty() }
            if (segments.size >= 2) {
                return TrustedUpdateSource(
                    githubRepoPrefix = "/${segments[0].lowercase()}/${segments[1].lowercase()}/",
                    customHost = null,
                )
            }
            return TrustedUpdateSource(
                githubRepoPrefix = DEFAULT_APP_UPDATE_REPO_PREFIX,
                customHost = null,
            )
        }
        if (!feedHost.endsWith(".githubusercontent.com")) {
            return TrustedUpdateSource(
                githubRepoPrefix = null,
                customHost = feedHost,
            )
        }
        return TrustedUpdateSource(
            githubRepoPrefix = DEFAULT_APP_UPDATE_REPO_PREFIX,
            customHost = null,
        )
    }

    private fun extractHostAndPath(url: String?): Pair<String, String>? {
        if (url.isNullOrBlank()) return null
        if (!url.startsWith("https://") || url.contains('\\')) return null
        val remainder = url.removePrefix("https://")
        val authority =
            remainder
                .substringBefore('/')
                .substringBefore('?')
                .substringBefore('#')
        if (authority.isEmpty() || authority.contains('@')) return null
        val host = authority.substringBefore(':').lowercase()
        val afterAuthority = remainder.substring(authority.length)
        val rawPath = afterAuthority.substringBefore('?').substringBefore('#')
        val path = if (rawPath.isEmpty()) "/" else rawPath
        return host to path
    }

    private fun hasTraversalSegment(path: String): Boolean {
        val lower = path.lowercase()
        if (lower.contains("%2e") || lower.contains("%2f") || lower.contains("%5c")) {
            return true
        }
        return path.split('/').any { it == ".." || it == "." }
    }

    /** Whether [url] is HTTPS on a host this download is allowed to use. */
    fun isAllowedDownloadUrl(url: String?): Boolean {
        val (host, _) = extractHostAndPath(url) ?: return false
        return ALLOWED_HOSTS.contains(host)
    }

    /**
     * Whether [url] is a direct eSIM-Matrix release APK asset hosted under the
     * build's configured GitHub repository Releases path (or custom HTTPS update host).
     */
    fun isAllowedAppUpdateUrl(
        url: String?,
        configuredFeedUrl: String? = null,
    ): Boolean {
        val (host, path) = extractHostAndPath(url) ?: return false
        if (hasTraversalSegment(path)) return false
        val lowerPath = path.lowercase()
        if (!lowerPath.endsWith(".apk")) return false
        val source = resolveTrustedUpdateSource(configuredFeedUrl)
        if (source.customHost != null) {
            return host == source.customHost
        }
        val repoPrefix = source.githubRepoPrefix ?: DEFAULT_APP_UPDATE_REPO_PREFIX
        return host == "github.com" &&
            lowerPath.startsWith("${repoPrefix}releases/download/")
    }

    /**
     * Redirect hop validation for [isAllowedAppUpdateUrl]: stays on the trusted
     * repository's GitHub Releases path, GitHub's release asset CDN hosts, or
     * the build's custom HTTPS update host.
     */
    fun isAllowedAppUpdateRedirectUrl(
        url: String?,
        configuredFeedUrl: String? = null,
    ): Boolean {
        val (host, path) = extractHostAndPath(url) ?: return false
        if (hasTraversalSegment(path)) return false
        val source = resolveTrustedUpdateSource(configuredFeedUrl)
        if (source.customHost != null) {
            return host == source.customHost
        }
        val repoPrefix = source.githubRepoPrefix ?: DEFAULT_APP_UPDATE_REPO_PREFIX
        if (host == "github.com") {
            return path.lowercase().startsWith("${repoPrefix}releases/")
        }
        return CDN_REDIRECT_HOSTS.contains(host)
    }

    /**
     * Fail-closed identity verification for a downloaded self-update APK before
     * handing it to the system package installer.
     *
     * Returns `null` when valid, or a machine-readable error code otherwise.
     */
    fun verifyAppUpdateArchiveIdentity(
        expectedPackageName: String,
        installedVersionCode: Long,
        installedSigners: Set<String>,
        archivePackageName: String?,
        archiveVersionCode: Long?,
        archiveSigners: Set<String>,
    ): String? {
        if (archivePackageName.isNullOrBlank() || archivePackageName != expectedPackageName) {
            return "PACKAGE_MISMATCH"
        }
        if (archiveVersionCode == null || archiveVersionCode <= installedVersionCode) {
            return "DOWNGRADE_NOT_ALLOWED"
        }
        if (installedSigners.isEmpty() || archiveSigners.isEmpty()) {
            return "SIGNER_CHECK_UNAVAILABLE"
        }
        if (archiveSigners != installedSigners) {
            return "SIGNER_MISMATCH"
        }
        return null
    }

    /** Whether [value] is a 64-character hexadecimal SHA-256 digest. */
    fun isValidSha256Hex(value: String?): Boolean =
        value != null &&
            value.length == 64 &&
            value.all { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' }

    /** Whether a body of [bytes] is a plausible size for an app update APK. */
    fun isPlausibleAppUpdateApk(bytes: Long): Boolean =
        bytes in MIN_APK_BYTES..MAX_APP_UPDATE_APK_BYTES

    /** The first downloadable `.apk` asset in a release body, or null. */
    fun apkUrlFromReleaseJson(body: String): String? {
        val assets = runCatching { JSONObject(body) }.getOrNull()?.optJSONArray("assets") ?: return null
        for (index in 0 until assets.length()) {
            val asset = assets.optJSONObject(index) ?: continue
            if (!asset.optString("name").endsWith(".apk")) continue
            val url = asset.optString("browser_download_url")
            if (isAllowedDownloadUrl(url)) return url
        }
        return null
    }

    /**
     * Sources to try in order: the release the API named first, the pin second.
     *
     * A URL that is missing, blank, not HTTPS, or not on an allowed host is
     * dropped rather than tried.
     */
    fun candidateUrls(latest: String?): List<String> {
        val urls = mutableListOf<String>()
        if (isAllowedDownloadUrl(latest)) urls.add(latest!!)
        if (!urls.contains(PINNED_APK_URL)) urls.add(PINNED_APK_URL)
        return urls
    }

    /** Whether a body of [bytes] is a plausible size for an APK. */
    fun isPlausibleApk(bytes: Long): Boolean =
        bytes in MIN_APK_BYTES..MAX_APK_BYTES
}
