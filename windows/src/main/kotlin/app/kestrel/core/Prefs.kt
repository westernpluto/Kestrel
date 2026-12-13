// Desktop version of android/.../core/Prefs.kt: settings in a JSON file in the user's app data
// folder (%APPDATA%\Kestrel on Windows) instead of Android's SharedPreferences.
package app.kestrel.core

import androidx.compose.runtime.mutableStateOf
import kotlinx.coroutines.CoroutineExceptionHandler
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import org.json.JSONObject
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlin.properties.ReadWriteProperty
import kotlin.reflect.KProperty

object Kestrel {
    /** An unexpected error in background work goes to the activity log instead of closing the app. */
    val errors = CoroutineExceptionHandler { _, error ->
        ActivityLog.add("Unexpected error: ${error.message ?: error.javaClass.simpleName}")
    }

    /** Work that outlives a screen (on the UI thread unless it switches). */
    val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate + errors)

    /** Kestrel's own folder: %APPDATA%\Kestrel (Windows), ~/.kestrel elsewhere. */
    val dataDir: File by lazy {
        val appData = System.getenv("APPDATA")
        val dir = if (!appData.isNullOrBlank()) File(appData, "Kestrel") else File(System.getProperty("user.home"), ".kestrel")
        dir.apply { mkdirs() }
    }
}

/** Kestrel's settings and saved data: one JSON file, written a moment after a change. */
object Prefs {
    private val file by lazy { File(Kestrel.dataDir, "settings.json") }
    private val lock = Any()
    private val values: JSONObject by lazy {
        runCatching { JSONObject(file.readText()) }.getOrNull() ?: JSONObject()
    }
    private val writer = Executors.newSingleThreadScheduledExecutor { r -> Thread(r, "kestrel-prefs").apply { isDaemon = true } }
    @Volatile private var pending = false

    private fun changed() {
        if (pending) return
        pending = true
        writer.schedule({ flush() }, 300, TimeUnit.MILLISECONDS)
    }

    /** Writes now (also at exit). */
    fun flush() {
        val text = synchronized(lock) {
            pending = false
            values.toString()
        }
        runCatching {
            val temp = File(file.parentFile, "settings.json.tmp")
            temp.writeText(text)
            if (!temp.renameTo(file)) {
                file.delete()
                temp.renameTo(file)
            }
        }
    }

    private fun put(key: String, value: Any?) {
        synchronized(lock) { if (value == null) values.remove(key) else values.put(key, value) }
        changed()
    }

    fun string(key: String): String? = synchronized(lock) { values.str(key) }
    fun setString(key: String, value: String?) = put(key, value)

    fun json(key: String): JSONObject? = string(key)?.let { runCatching { JSONObject(it) }.getOrNull() }
    fun setJson(key: String, value: JSONObject?) = setString(key, value?.toString())

    fun bool(key: String, default: Boolean = false): Boolean = synchronized(lock) { values.bool(key) } ?: default
    fun setBool(key: String, value: Boolean) = put(key, value)

    fun float(key: String, default: Float): Float = synchronized(lock) { values.double(key)?.toFloat() } ?: default
    fun setFloat(key: String, value: Float) = put(key, value.toDouble())
}

/** A saved setting that Compose screens redraw for. */
class BoolPref(private val key: String, private val default: Boolean) : ReadWriteProperty<Any?, Boolean> {
    private val state by lazy { mutableStateOf(Prefs.bool(key, default)) }
    override fun getValue(thisRef: Any?, property: KProperty<*>): Boolean = state.value
    override fun setValue(thisRef: Any?, property: KProperty<*>, value: Boolean) {
        state.value = value
        Prefs.setBool(key, value)
    }
}

class StringPref(private val key: String, private val default: String) : ReadWriteProperty<Any?, String> {
    private val state by lazy { mutableStateOf(Prefs.string(key) ?: default) }
    override fun getValue(thisRef: Any?, property: KProperty<*>): String = state.value
    override fun setValue(thisRef: Any?, property: KProperty<*>, value: String) {
        state.value = value
        Prefs.setString(key, value)
    }
}

class FloatPref(private val key: String, private val default: Float) : ReadWriteProperty<Any?, Float> {
    private val state by lazy { mutableStateOf(Prefs.float(key, default)) }
    override fun getValue(thisRef: Any?, property: KProperty<*>): Float = state.value
    override fun setValue(thisRef: Any?, property: KProperty<*>, value: Float) {
        state.value = value
        Prefs.setFloat(key, value)
    }
}
