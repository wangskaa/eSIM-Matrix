package io.github.hg552.esimmatrix.vowifi

/**
 * Safety guard for reader-backed VoWiFi dialing.
 * External SIM reader VoWiFi cannot provide verified location/PSAP emergency routing.
 */
internal object VowifiEmergencyGuard {
    private val EMERGENCY_NUMBERS = setOf(
        "000", "08", "110", "112", "118", "119", "120", "122", "911", "999",
    )

    fun normalizeDigits(raw: String): String =
        raw.trim().replace(Regex("[\\s\\-().]"), "")

    fun isEmergencyNumber(raw: String): Boolean {
        val cleaned = normalizeDigits(raw).removePrefix("+")
        return cleaned in EMERGENCY_NUMBERS
    }

    fun validateDialTarget(raw: String): String? {
        val normalized = normalizeDigits(raw)
        if (normalized.isEmpty()) {
            return "A destination phone number is required."
        }
        if (isEmergencyNumber(normalized)) {
            return "Emergency calling is not supported over external-reader VoWiFi. Use your phone's native dialer."
        }
        return null
    }
}
