package app.orbit

import android.content.ClipData
import android.os.PersistableBundle

/** Marks clips Orbit itself put on the phone's clipboard (from the Mac), so they're never sent back. */
const val FROM_ORBIT = "app.orbit.fromOrbit"

fun ClipData.markFromOrbit(): ClipData = apply {
    description.extras = PersistableBundle().apply { putBoolean(FROM_ORBIT, true) }
}
