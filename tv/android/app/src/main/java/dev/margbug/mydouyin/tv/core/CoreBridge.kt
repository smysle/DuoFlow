package dev.margbug.mydouyin.tv.core

import java.io.File

/**
 * JNI entry points of libmydouyin_core.so (contract §3). The class must keep this exact
 * package, name and signatures: cmd/tvcore exports `Java_dev_margbug_mydouyin_tv_core_CoreBridge_*`.
 */
object CoreBridge {
    private var tried = false
    private var loadError: Throwable? = null

    @Volatile var isLoaded = false
        private set

    /**
     * Loads the library on the first call and returns why it failed, or null. Go's runtime starts
     * inside loadLibrary, so stderr goes to [dataDir] first: a crash there leaves its output (#224).
     */
    @Synchronized fun load(dataDir: File): Throwable? {
        if (!tried) {
            tried = true
            NativeCrash.redirectStderr(dataDir)
            loadError = try {
                System.loadLibrary("mydouyin_core")
                null
            } catch (e: UnsatisfiedLinkError) {
                e
            } catch (e: SecurityException) {
                e
            }
            isLoaded = loadError == null
        }
        return loadError
    }

    external fun startCore(dataDir: String, cacheDir: String, configJson: String): String
    external fun stopCore()
    external fun trimMemory(level: Int)
}
