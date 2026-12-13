package app.kestrel.desktop.player

import app.kestrel.core.ActivityLog
import com.sun.jna.NativeLibrary
import uk.co.caprica.vlcj.binding.support.runtime.RuntimeUtil
import uk.co.caprica.vlcj.factory.discovery.NativeDiscovery
import java.io.File

/** Finds libVLC: Kestrel's own copy (the `vlc` folder in the app's resources), else an installed VLC. */
object VlcLibrary {
    /** Extra libVLC arguments (tests on a computer without sound: KESTREL_VLC_ARGS="--aout=dummy"). */
    val extraArgs: List<String> = System.getenv("KESTREL_VLC_ARGS")?.split(' ')?.filter { it.isNotBlank() }.orEmpty()

    private var loaded = false

    /** The folder with Kestrel's own libvlc (null when there isn't one, e.g. running from source). */
    val bundled: File?
        get() {
            val resources = System.getProperty("compose.application.resources.dir") ?: return null
            return File(resources, "vlc").takeIf { File(it, "libvlc.dll").exists() || File(it, "libvlc.so").exists() }
        }

    @Synchronized
    fun load() {
        if (loaded) return
        loaded = true
        val dir = bundled
        if (dir != null) {
            NativeLibrary.addSearchPath(RuntimeUtil.getLibVlcCoreLibraryName(), dir.absolutePath)
            NativeLibrary.addSearchPath(RuntimeUtil.getLibVlcLibraryName(), dir.absolutePath)
            ActivityLog.add("Video: Kestrel's own VLC (${dir.absolutePath})")
            return
        }
        val found = NativeDiscovery().discover()
        ActivityLog.add(if (found) "Video: VLC installed on this computer" else "Video: VLC not found")
    }
}
