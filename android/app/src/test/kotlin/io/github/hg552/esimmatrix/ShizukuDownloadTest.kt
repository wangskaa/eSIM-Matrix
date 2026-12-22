package io.github.hg552.esimmatrix

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ShizukuDownloadTest {
    private val apkUrl = "https://github.com/RikkaApps/Shizuku/releases/download/v13.6.0/app.apk"

    @Test
    fun picksTheFirstApkAssetFromTheReleaseBody() {
        val body =
            """
            {
              "tag_name": "v13.6.0",
              "assets": [
                {"name": "checksums.txt", "browser_download_url": "https://github.com/x/sums"},
                {"name": "shizuku-release.apk", "browser_download_url": "$apkUrl"},
                {"name": "shizuku-debug.apk", "browser_download_url": "https://github.com/x/debug.apk"}
              ]
            }
            """
        assertEquals(apkUrl, ShizukuDownload.apkUrlFromReleaseJson(body))
    }

    @Test
    fun ignoresAssetsThatAreNotDownloadableApks() {
        val body =
            """
            {
              "assets": [
                {"name": "notes.apk.txt", "browser_download_url": "https://github.com/x/notes"},
                {"name": "shizuku.apk", "browser_download_url": "http://github.com/x/insecure.apk"},
                {"name": "shizuku.apk", "browser_download_url": ""}
              ]
            }
            """
        assertNull(ShizukuDownload.apkUrlFromReleaseJson(body))
    }

    @Test
    fun refusesAnApkHostedSomewhereElse() {
        // The release body is data, not authority: a compromised or replaced
        // asset must not be able to point the installer at an arbitrary host.
        val body =
            """
            {
              "assets": [
                {"name": "shizuku.apk", "browser_download_url": "https://evil.example/shizuku.apk"}
              ]
            }
            """
        assertNull(ShizukuDownload.apkUrlFromReleaseJson(body))
    }

    @Test
    fun toleratesAnAbsentOrUnrelatedReleaseBody() {
        assertNull(ShizukuDownload.apkUrlFromReleaseJson("{}"))
        assertNull(ShizukuDownload.apkUrlFromReleaseJson("""{"assets": []}"""))
    }

    @Test
    fun fallsBackToThePinWhenTheApiGivesNothing() {
        assertEquals(
            listOf(ShizukuDownload.PINNED_APK_URL),
            ShizukuDownload.candidateUrls(null),
        )
        assertEquals(
            listOf(ShizukuDownload.PINNED_APK_URL),
            ShizukuDownload.candidateUrls("   "),
        )
    }

    @Test
    fun triesTheLatestReleaseBeforeThePin() {
        assertEquals(
            listOf(apkUrl, ShizukuDownload.PINNED_APK_URL),
            ShizukuDownload.candidateUrls(apkUrl),
        )
    }

    @Test
    fun doesNotTryThePinnedUrlTwice() {
        assertEquals(
            listOf(ShizukuDownload.PINNED_APK_URL),
            ShizukuDownload.candidateUrls(ShizukuDownload.PINNED_APK_URL),
        )
    }

    @Test
    fun rejectsInsecureOrForeignUrlsFromTheApi() {
        listOf(
            "http://github.com/shizuku.apk",
            "https://evil.example/shizuku.apk",
            "https://github.com.evil.example/shizuku.apk",
            "https://user@evil.example/shizuku.apk",
            "https://evil.example@github.com/shizuku.apk",
        ).forEach { url ->
            assertFalse("should reject $url", ShizukuDownload.isAllowedDownloadUrl(url))
            assertEquals(
                "candidate list for $url",
                listOf(ShizukuDownload.PINNED_APK_URL),
                ShizukuDownload.candidateUrls(url),
            )
        }
    }

    @Test
    fun acceptsTheHostsGithubActuallyRedirectsTo() {
        listOf(
            "https://github.com/a/b.apk",
            "https://objects.githubusercontent.com/a/b.apk?sig=1",
            "https://release-assets.githubusercontent.com/a/b.apk",
        ).forEach { url ->
            assertTrue("should accept $url", ShizukuDownload.isAllowedDownloadUrl(url))
        }
    }

    @Test
    fun rejectsBodiesOutsideThePlausibleApkRange() {
        // An HTML error page is a few kilobytes; the real APK is over 2 MB.
        assertFalse(ShizukuDownload.isPlausibleApk(0))
        assertFalse(ShizukuDownload.isPlausibleApk(ShizukuDownload.MIN_APK_BYTES - 1))
        assertTrue(ShizukuDownload.isPlausibleApk(ShizukuDownload.MIN_APK_BYTES))
        assertTrue(ShizukuDownload.isPlausibleApk(2_571_773))
        // Nothing legitimate is this large; the download aborts instead of
        // filling the data partition.
        assertFalse(ShizukuDownload.isPlausibleApk(ShizukuDownload.MAX_APK_BYTES + 1))
    }

    @Test
    fun pinsTheReleaseSigner() {
        // 32 bytes of SHA-256, lowercase hex; the value the installer compares
        // the downloaded APK against.
        assertEquals(64, ShizukuDownload.SIGNER_SHA256.length)
        assertTrue(
            ShizukuDownload.SIGNER_SHA256.all { it in '0'..'9' || it in 'a'..'f' },
        )
        assertTrue(ShizukuDownload.isValidSha256Hex(ShizukuDownload.SIGNER_SHA256))
        assertTrue(ShizukuDownload.isValidSha256Hex(ShizukuDownload.SIGNER_SHA256.uppercase()))
        assertFalse(ShizukuDownload.isValidSha256Hex(null))
        assertFalse(ShizukuDownload.isValidSha256Hex("abc123"))
        assertFalse(ShizukuDownload.isValidSha256Hex("g".repeat(64)))
        assertTrue(ShizukuDownload.isPlausibleAppUpdateApk(55_000_000L))
        assertFalse(ShizukuDownload.isPlausibleAppUpdateApk(ShizukuDownload.MAX_APP_UPDATE_APK_BYTES + 1))
    }

    @Test
    fun restrictsAppUpdateUrlsToProjectReleasesAndValidRedirects() {
        assertTrue(
            ShizukuDownload.isAllowedAppUpdateUrl(
                "https://github.com/wangskaa/eSIM-Matrix/releases/download/v1.4.8/eSIM-Matrix-v1.4.8.apk",
            ),
        )
        listOf(
            "https://github.com/attacker/eSIM-Matrix/releases/download/v1.4.8/evil.apk",
            "https://github.com/wangskaa/eSIM-Matrix/releases/download/../../attacker/repo/evil.apk",
            "https://github.com/wangskaa/eSIM-Matrix/releases/download/%2e%2e/evil.apk",
            "https://github.com/wangskaa/eSIM-Matrix/releases/tag/v1.4.8",
            "https://objects.githubusercontent.com/some/asset.apk",
            "http://github.com/wangskaa/eSIM-Matrix/releases/download/v1.4.8/eSIM-Matrix-v1.4.8.apk",
            "https://user@github.com/wangskaa/eSIM-Matrix/releases/download/v1.4.8/eSIM-Matrix-v1.4.8.apk",
        ).forEach { url ->
            assertFalse("should reject initial app update URL $url", ShizukuDownload.isAllowedAppUpdateUrl(url))
        }

        assertTrue(
            ShizukuDownload.isAllowedAppUpdateRedirectUrl(
                "https://objects.githubusercontent.com/github-production-release-asset-123/file.apk",
            ),
        )
        assertTrue(
            ShizukuDownload.isAllowedAppUpdateRedirectUrl(
                "https://release-assets.githubusercontent.com/github-production-release-asset-123/file.apk",
            ),
        )
        assertFalse(
            ShizukuDownload.isAllowedAppUpdateRedirectUrl(
                "https://github.com/attacker/repo/releases/download/v1/bad.apk",
            ),
        )
    }

    @Test
    fun honorsConfiguredForkOrCustomHttpsFeedHostWithoutWeakeningForeignRepoRejection() {
        val forkFeed =
            "https://github.com/myfork/eSIM-Matrix/releases/download/update-feed/update_feed.json"
        assertTrue(
            ShizukuDownload.isAllowedAppUpdateUrl(
                "https://github.com/myfork/eSIM-Matrix/releases/download/v1.4.9/eSIM-Matrix-v1.4.9.apk",
                configuredFeedUrl = forkFeed,
            ),
        )
        assertFalse(
            ShizukuDownload.isAllowedAppUpdateUrl(
                "https://github.com/wangskaa/eSIM-Matrix/releases/download/v1.4.9/eSIM-Matrix-v1.4.9.apk",
                configuredFeedUrl = forkFeed,
            ),
        )
        assertTrue(
            ShizukuDownload.isAllowedAppUpdateRedirectUrl(
                "https://objects.githubusercontent.com/github-production-release-asset-999/app.apk",
                configuredFeedUrl = forkFeed,
            ),
        )

        val customFeed = "https://updates.example.org/esim/update_feed.json"
        assertTrue(
            ShizukuDownload.isAllowedAppUpdateUrl(
                "https://updates.example.org/releases/v1.4.9/eSIM-Matrix.apk",
                configuredFeedUrl = customFeed,
            ),
        )
        assertFalse(
            ShizukuDownload.isAllowedAppUpdateUrl(
                "http://updates.example.org/releases/v1.4.9/eSIM-Matrix.apk",
                configuredFeedUrl = customFeed,
            ),
        )
        assertFalse(
            ShizukuDownload.isAllowedAppUpdateRedirectUrl(
                "https://evil.example/releases/v1.4.9/eSIM-Matrix.apk",
                configuredFeedUrl = customFeed,
            ),
        )
    }

    @Test
    fun verifyAppUpdateArchiveIdentityFailsClosedOnMismatchOrDowngrade() {
        val signers = setOf("a".repeat(64), "b".repeat(64), "c".repeat(64))
        assertNull(
            ShizukuDownload.verifyAppUpdateArchiveIdentity(
                expectedPackageName = "io.github.hg552.esimmatrix.multi",
                installedVersionCode = 147L,
                installedSigners = signers,
                archivePackageName = "io.github.hg552.esimmatrix.multi",
                archiveVersionCode = 148L,
                archiveSigners = signers,
            ),
        )
        assertEquals(
            "PACKAGE_MISMATCH",
            ShizukuDownload.verifyAppUpdateArchiveIdentity(
                expectedPackageName = "io.github.hg552.esimmatrix.multi",
                installedVersionCode = 147L,
                installedSigners = signers,
                archivePackageName = "com.imposter.app",
                archiveVersionCode = 999L,
                archiveSigners = signers,
            ),
        )
        assertEquals(
            "DOWNGRADE_NOT_ALLOWED",
            ShizukuDownload.verifyAppUpdateArchiveIdentity(
                expectedPackageName = "io.github.hg552.esimmatrix.multi",
                installedVersionCode = 147L,
                installedSigners = signers,
                archivePackageName = "io.github.hg552.esimmatrix.multi",
                archiveVersionCode = 147L,
                archiveSigners = signers,
            ),
        )
        assertEquals(
            "SIGNER_CHECK_UNAVAILABLE",
            ShizukuDownload.verifyAppUpdateArchiveIdentity(
                expectedPackageName = "io.github.hg552.esimmatrix.multi",
                installedVersionCode = 147L,
                installedSigners = emptySet(),
                archivePackageName = "io.github.hg552.esimmatrix.multi",
                archiveVersionCode = 148L,
                archiveSigners = signers,
            ),
        )
        assertEquals(
            "SIGNER_MISMATCH",
            ShizukuDownload.verifyAppUpdateArchiveIdentity(
                expectedPackageName = "io.github.hg552.esimmatrix.multi",
                installedVersionCode = 147L,
                installedSigners = signers,
                archivePackageName = "io.github.hg552.esimmatrix.multi",
                archiveVersionCode = 148L,
                archiveSigners = setOf("d".repeat(64)),
            ),
        )
    }
}
