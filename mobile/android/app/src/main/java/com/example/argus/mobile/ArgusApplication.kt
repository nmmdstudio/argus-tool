package com.example.argus.mobile

import android.app.Application
import com.example.argus.mobile.data.BonjourDiscovery
import com.example.argus.mobile.data.HostStore

/** Process-wide singletons. Small enough that a DI framework would add more than it removes. */
class ArgusApplication : Application() {
    val hostStore: HostStore by lazy { HostStore(this) }
    val discovery: BonjourDiscovery by lazy { BonjourDiscovery(this) }
}
