package io.github.hg552.esimmatrix.vowifi

import java.lang.reflect.InvocationTargetException
import java.lang.reflect.Method
import java.lang.reflect.Proxy

/**
 * Runtime bridge to the gomobile-compiled `mobilecore.aar` package
 * (`io.github.hg552.esimmatrix.vowifi.mobilecore`).
 *
 * Reflection keeps the plugin compilable even in environments where
 * `scripts/build_android_vowifi.{sh,ps1}` has not generated `mobilecore.aar` yet,
 * while dispatching directly to cached reflective Method handles at runtime.
 */
internal interface MobilecoreHostCallbacks {
    @Throws(Exception::class)
    fun exchangeAPDUs(requestJson: String): String

    fun onEvent(eventJson: String)

    @Throws(Exception::class)
    fun storeSMS(eventJson: String)
}

internal class MobilecoreEngineHandle private constructor(
    private val instance: Any,
    private val startMethod: Method,
    private val stopMethod: Method,
    private val statusMethod: Method,
    private val commandMethod: Method,
    private val readPcmMethod: Method,
    private val writePcmMethod: Method,
) {
    @Throws(Exception::class)
    fun start(configJson: String) {
        unwrap { startMethod.invoke(instance, configJson) }
    }

    @Throws(Exception::class)
    fun stop() {
        unwrap { stopMethod.invoke(instance) }
    }

    fun status(): String {
        return unwrap { statusMethod.invoke(instance) as? String ?: "{}" }
    }

    @Throws(Exception::class)
    fun command(requestJson: String): String {
        return unwrap {
            commandMethod.invoke(instance, requestJson) as? String
                ?: throw IllegalStateException("The IMS engine returned no response.")
        }
    }

    fun readPCM(): ByteArray? {
        return try {
            readPcmMethod.invoke(instance) as? ByteArray
        } catch (_: Throwable) {
            null
        }
    }

    @Throws(Exception::class)
    fun writePCM(pcm: ByteArray) {
        unwrap { writePcmMethod.invoke(instance, pcm) }
    }

    companion object {
        private const val PKG = "io.github.hg552.esimmatrix.vowifi.mobilecore"

        @Volatile
        private var cachedClasses: LoadedMobilecore? = null

        private data class LoadedMobilecore(
            val mobilecoreClass: Class<*>,
            val hostClass: Class<*>,
            val newEngineMethod: Method,
            val startMethod: Method,
            val stopMethod: Method,
            val statusMethod: Method,
            val commandMethod: Method,
            val readPcmMethod: Method,
            val writePcmMethod: Method,
        )

        fun isAvailable(): Boolean = runCatching { load() }.isSuccess

        @Throws(Exception::class)
        fun create(callbacks: MobilecoreHostCallbacks): MobilecoreEngineHandle {
            val loaded = load()
            val proxy = Proxy.newProxyInstance(
                loaded.hostClass.classLoader,
                arrayOf(loaded.hostClass),
            ) { _, method, args ->
                when (method.name) {
                    "exchangeAPDUs" -> callbacks.exchangeAPDUs(args?.firstOrNull() as? String ?: "")
                    "onEvent" -> {
                        callbacks.onEvent(args?.firstOrNull() as? String ?: "")
                        null
                    }
                    "storeSMS" -> {
                        callbacks.storeSMS(args?.firstOrNull() as? String ?: "")
                        null
                    }
                    "toString" -> "MobilecoreHostProxy"
                    "hashCode" -> System.identityHashCode(callbacks)
                    "equals" -> false
                    else -> null
                }
            }
            val rawEngine = unwrap { loaded.newEngineMethod.invoke(null, proxy) }
                ?: throw IllegalStateException("Cannot create the Android VoWiFi IMS engine.")
            return MobilecoreEngineHandle(
                instance = rawEngine,
                startMethod = loaded.startMethod,
                stopMethod = loaded.stopMethod,
                statusMethod = loaded.statusMethod,
                commandMethod = loaded.commandMethod,
                readPcmMethod = loaded.readPcmMethod,
                writePcmMethod = loaded.writePcmMethod,
            )
        }

        private fun load(): LoadedMobilecore {
            cachedClasses?.let { return it }
            synchronized(this) {
                cachedClasses?.let { return it }
                val mobilecoreClass = try {
                    Class.forName("$PKG.Mobilecore")
                } catch (e: ClassNotFoundException) {
                    throw IllegalStateException(
                        "Android VoWiFi native engine (mobilecore.aar) is not bundled in this build. " +
                            "Run scripts/build_android_vowifi.sh or scripts/build_android_vowifi.ps1 first.",
                        e,
                    )
                }
                val hostClass = Class.forName("$PKG.Host")
                val engineClass = Class.forName("$PKG.Engine")
                val loaded = LoadedMobilecore(
                    mobilecoreClass = mobilecoreClass,
                    hostClass = hostClass,
                    newEngineMethod = mobilecoreClass.getMethod("newEngine", hostClass),
                    startMethod = engineClass.getMethod("start", String::class.java),
                    stopMethod = engineClass.getMethod("stop"),
                    statusMethod = engineClass.getMethod("status"),
                    commandMethod = engineClass.getMethod("command", String::class.java),
                    readPcmMethod = engineClass.getMethod("readPCM"),
                    writePcmMethod = engineClass.getMethod("writePCM", ByteArray::class.java),
                )
                cachedClasses = loaded
                return loaded
            }
        }

        private inline fun <T> unwrap(block: () -> T): T {
            try {
                return block()
            } catch (e: InvocationTargetException) {
                val target = e.targetException
                if (target is Exception) throw target
                throw RuntimeException(target?.message ?: e.message, target ?: e)
            }
        }
    }
}
