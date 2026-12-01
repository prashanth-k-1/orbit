package app.orbit

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket
import kotlin.coroutines.resume

/** Finds the Mac: Bonjour first, then a quick scan of Wi-Fi / hotspot / USB-tether subnets. */
object Discovery {
    private const val SERVICE_TYPE = "_orbit._tcp"

    suspend fun bonjour(ctx: Context, timeoutMs: Long = 4000): List<String> {
        val nsd = ctx.getSystemService(NsdManager::class.java) ?: return emptyList()
        val found = Channel<NsdServiceInfo>(Channel.UNLIMITED)
        val listener = object : NsdManager.DiscoveryListener {
            override fun onServiceFound(info: NsdServiceInfo) { found.trySend(info) }
            override fun onStartDiscoveryFailed(type: String, code: Int) { found.close() }
            override fun onDiscoveryStarted(type: String) {}
            override fun onDiscoveryStopped(type: String) {}
            override fun onServiceLost(info: NsdServiceInfo) {}
            override fun onStopDiscoveryFailed(type: String, code: Int) {}
        }
        try {
            nsd.discoverServices(SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener)
        } catch (e: Exception) {
            return emptyList()
        }
        val hosts = mutableListOf<String>()
        try {
            withTimeoutOrNull(timeoutMs) {
                for (info in found) {
                    val host = resolve(nsd, info)
                    if (host != null) {
                        hosts += host
                        break
                    }
                }
            }
        } finally {
            runCatching { nsd.stopServiceDiscovery(listener) }
        }
        return hosts
    }

    @Suppress("DEPRECATION")
    private suspend fun resolve(nsd: NsdManager, info: NsdServiceInfo): String? =
        suspendCancellableCoroutine { cont ->
            try {
                nsd.resolveService(info, object : NsdManager.ResolveListener {
                    override fun onResolveFailed(si: NsdServiceInfo, code: Int) {
                        if (cont.isActive) cont.resume(null)
                    }

                    override fun onServiceResolved(si: NsdServiceInfo) {
                        if (cont.isActive) cont.resume(si.host?.hostAddress)
                    }
                })
            } catch (e: Exception) {
                if (cont.isActive) cont.resume(null)
            }
        }

    /**
     * When the Mac is on the phone's own hotspot (or USB tether), Bonjour isn't always
     * reliable, so probe the local /24 for the Orbit port. Takes about a second.
     */
    suspend fun scanLocal(port: Int): List<String> = withContext(Dispatchers.IO) {
        val prefixes = listOf("wlan", "ap", "swlan", "softap", "rndis", "usb", "ncm", "eth", "bt-pan")
        val candidates = mutableListOf<String>()
        runCatching {
            for (nif in NetworkInterface.getNetworkInterfaces()) {
                if (!nif.isUp || nif.isLoopback || prefixes.none { nif.name.startsWith(it) }) continue
                for (ia in nif.interfaceAddresses) {
                    val addr = ia.address as? Inet4Address ?: continue
                    if (!addr.isSiteLocalAddress || ia.networkPrefixLength < 16) continue
                    val own = addr.address
                    for (last in 1..254) {
                        if (last == own[3].toInt() and 0xff) continue
                        candidates += "${own[0].toInt() and 0xff}.${own[1].toInt() and 0xff}.${own[2].toInt() and 0xff}.$last"
                    }
                }
            }
        }
        if (candidates.isEmpty()) return@withContext emptyList()
        val gate = Semaphore(64)
        coroutineScope {
            candidates.distinct().map { ip ->
                async {
                    gate.withPermit {
                        runCatching {
                            Socket().use { it.connect(InetSocketAddress(ip, port), 350) }
                            ip
                        }.getOrNull()
                    }
                }
            }.awaitAll().filterNotNull()
        }
    }
}
