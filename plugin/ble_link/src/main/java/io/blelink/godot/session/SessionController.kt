package io.blelink.godot

import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.bluetooth.le.ScanResult
import android.content.Context
import android.os.Handler
import android.os.SystemClock
import java.security.SecureRandom
import java.util.UUID
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

@SuppressLint("MissingPermission")
internal class SessionController(private val context: Context, private val handler: Handler,
    private val adapter: () -> BluetoothAdapter?, private val manager: () -> BluetoothManager?,
    private val missingPermissions: () -> List<String>, private val getStatus: () -> String) {
    private class Peer(val device: BluetoothDevice, var token: Long, var info: ByteArray, var rssi: Int, var seen: Long, var reported: Long)

    private val apiLock = Any()
    private val events = SessionEventQueue()
    private var queuedBytes = 0
    private var queuedMessages = 0
    @Volatile private var requestedEpoch = 0L
    @Volatile private var activeEpoch = 0L
    private var overflow = false
    private val callbackCount = AtomicInteger()
    private val callbackOverflow = AtomicBoolean()
    private val random = SecureRandom()

    // Everything below is touched only on [handler]'s thread.
    private var session = 0
    private val state = SessionState()
    private val running get() = state.running
    private var mode = MODE_AUTO
    private var serviceUuid: UUID? = null
    private var info = ByteArray(0)
    private var sessionKey: ByteArray? = null
    private var security: SessionSecurity? = null
    private var token = 0L
    private val role get() = state.role
    private var mtu = 23
    private val peers = HashMap<String, Peer>()
    private var autoTask: Runnable? = null
    private var retryTask: Runnable? = null

    private var target: Peer? = null
    private var attempts = 0
    private var connectTimeout: Runnable? = null
    private val linked get() = state.linked
    private fun canClaim() = running && role == ROLE_NONE && target == null
    private val discovery = PeerDiscovery(adapter, ::post, ::seen, ::fail, ::hostUnavailable)
    private val central = BleCentral(context, ::post, { state.transportReady(ROLE_CLIENT) }, { mtu = it.coerceIn(23, 517) },
        ::clientGreeting, { channel.receive(it) }, { channel.completeFrame(it) },
        { reason -> if (linked) lose(reason) else retryConnect(reason) })
    private val peripheral = BlePeripheral(context, manager, ::post, ::canClaim, ::startAdvertising,
        ::hostClaimed, { mtu = it.coerceIn(23, 517) }, { channel.receive(it) }, { channel.completeFrame(it) }, ::hostUnavailable, ::lose)
    private val lifecycle = BluetoothLifecycle(context, handler, missingPermissions, ::post, ::lose)
    private val channel: ReliableChannel = ReliableChannel(HandlerScheduler(handler),
        transport = { when (role) { ROLE_CLIENT -> central; ROLE_HOST -> peripheral; else -> null } },
        mtu = { mtu }, active = { running && activeEpoch == requestedEpoch }, linked = { linked },
        onGreeting = ::greet, onMessage = { emit("message", "data" to it) },
        onRelease = { releaseReservation(activeEpoch, it) }, onFailure = ::lose,
        guard = ::guarded, security = { security })

    fun poll(): Map<String, Any> = synchronized(apiLock) {
        events.poll() ?: emptyMap()
    }
    fun statusEvent(status: String) { emit("status", "status" to status) }
    fun errorEvent(reason: String) { emit("error", "message" to reason) }
    /** Starts searching. mode: 0 auto, 1 host, 2 join. info: up to 22 bytes shown to the other side. */
    fun start(service: String, mode: Int, info: ByteArray, key: ByteArray? = null): Boolean {
        if (key != null && key.size != SessionSecurity.KEY_SIZE) return false
        val uuid = try { UUID.fromString(service) } catch (e: IllegalArgumentException) { return false }
        if (!uuid.toString().equals(service, ignoreCase = true)) return false
        if (mode !in MODE_AUTO..MODE_JOIN || info.size > MAX_INFO || getStatus() != "ready") return false
        val payload = info.copyOf()
        val secret = key?.copyOf()
        synchronized(apiLock) {
            val epoch = ++requestedEpoch
            clearApiQueues()
            val accepted = handler.post {
                if (epoch != requestedEpoch) { secret?.fill(0); return@post }
                reset()
                activeEpoch = epoch
                sessionKey = secret
                guarded { begin(uuid, mode, payload) }
            }
            if (!accepted) secret?.fill(0)
            return accepted
        }
    }

    /** In join mode, connects to a peer reported by a "peer" event. */
    fun connectTo(peerId: String) {
        val epoch = requestedEpoch
        post {
            if (epoch != activeEpoch || epoch != requestedEpoch) return@post
            val peer = peers[peerId] ?: return@post
            if (SystemClock.elapsedRealtime() - peer.seen > PEER_STALE_MS) return@post
            if (running && role == ROLE_NONE && target == null) connect(peer)
        }
    }

    /** Leaves the link or stops searching. The other side receives "disconnected". */
    fun stop() {
        synchronized(apiLock) {
            val epoch = ++requestedEpoch
            clearApiQueues()
            handler.post { if (epoch == requestedEpoch) reset() }
        }
    }

    /** Queues one message (up to 1 MiB); delivered whole and in order. False when not linked. */
    fun send(data: ByteArray): Boolean {
        synchronized(apiLock) {
            val epoch = requestedEpoch
            if (!linked || activeEpoch != epoch || data.size > MAX_MESSAGE ||
                queuedMessages >= MAX_QUEUED_MESSAGES || queuedBytes + data.size > MAX_QUEUED_BYTES) return false
            queuedMessages++
            queuedBytes += data.size
            val copy = data.copyOf()
            val accepted = handler.post {
                if (epoch == activeEpoch && epoch == requestedEpoch && linked) guarded { channel.enqueue(copy) }
                else releaseReservation(epoch, copy.size)
            }
            if (!accepted) releaseReservation(epoch, copy.size)
            return accepted
        }
    }

    fun destroy() { stop() }
    private fun clearApiQueues() {
        events.clear(); queuedBytes = 0; queuedMessages = 0; overflow = false
    }

    private fun releaseReservation(epoch: Long, bytes: Int) = synchronized(apiLock) {
        if (epoch == requestedEpoch && queuedMessages > 0) {
            queuedMessages--; queuedBytes = (queuedBytes - bytes).coerceAtLeast(0)
        }
    }

    private fun guarded(block: () -> Unit) {
        try { block() } catch (_: SecurityException) { lose("permission_revoked") }
        catch (_: IllegalStateException) { lose("bluetooth_state_error") }
    }

    private fun post(block: () -> Unit) {
        if (callbackCount.incrementAndGet() > MAX_CALLBACKS) {
            callbackCount.decrementAndGet()
            if (callbackOverflow.compareAndSet(false, true)) {
                val epoch = activeEpoch
                if (!handler.post {
                    callbackOverflow.set(false)
                    if (epoch == activeEpoch && epoch == requestedEpoch && running) lose("callback_queue_full")
                }) callbackOverflow.set(false)
            }
            return
        }
        val epoch = activeEpoch
        if (!handler.post {
            try { if (epoch == activeEpoch && epoch == requestedEpoch && running) guarded(block) } finally { callbackCount.decrementAndGet() }
        }) callbackCount.decrementAndGet()
    }

    private fun begin(uuid: UUID, startMode: Int, payload: ByteArray) {
        val status = getStatus()
        if (status != "ready") return fail(if (status == "permission_needed") "permission_revoked" else status)
        val adapter = adapter() ?: return fail("unsupported")
        serviceUuid = uuid
        mode = startMode
        info = payload
        state.begin()
        lifecycle.start()
        val canAdvertise = adapter.bluetoothLeAdvertiser != null && adapter.isMultipleAdvertisementSupported
        // Token 0 never advertises, so such a device always connects as the client.
        token = if (canAdvertise && mode != MODE_JOIN) 1L + random.nextInt(Int.MAX_VALUE) else 0L
        if (mode == MODE_HOST && !canAdvertise) return fail("advertise_unsupported")
        emitState("searching")
        if (token != 0L) peripheral.openServer(uuid)
        if (running && mode != MODE_HOST) startScan()
    }

    private fun reset() {
        session++
        state.reset()
        security?.close(); security = null
        sessionKey?.fill(0); sessionKey = null
        discovery.stopScan(); discovery.stopAdvertising()
        connectTimeout?.let { handler.removeCallbacks(it) }; connectTimeout = null
        central.close(); peripheral.close(); lifecycle.stop()
        peers.clear(); channel.reset()
        synchronized(apiLock) {
            if (activeEpoch == requestedEpoch) { queuedBytes = 0; queuedMessages = 0 }
        }
        autoTask?.let { handler.removeCallbacks(it) }; autoTask = null
        retryTask?.let { handler.removeCallbacks(it) }; retryTask = null
        target = null; attempts = 0; mtu = 23
    }
    private fun fail(reason: String) {
        reset()
        emit("error", "message" to reason, terminal = true)
        emit("state", "state" to "idle", terminal = true)
    }

    /** The link or search ended for a reason outside this device's control. */
    private fun lose(reason: String) {
        val wasLinked = linked
        reset()
        if (wasLinked) emit("disconnected", "reason" to reason, terminal = true) else emit("error", "message" to reason, terminal = true)
        emit("state", "state" to "idle", terminal = true)
    }

    private fun startScan() { serviceUuid?.let(discovery::startScan) }
    private fun stopScan() = discovery.stopScan()
    private fun startAdvertising() { serviceUuid?.let { discovery.startAdvertising(it, token, info) } }
    private fun stopAdvertising() = discovery.stopAdvertising()
    private fun seen(result: ScanResult) {
        if (!running || role != ROLE_NONE) return
        // iOS cannot advertise manufacturer data. Its foreground local name carries
        // only the V2 election token; the full info still arrives in the greeting.
        val record = result.scanRecord ?: return
        val data = record.getManufacturerSpecificData(COMPANY_ID)
        val discovery = DiscoveryBeacon.parse(data, record.deviceName) ?: return
        val peerToken = discovery.token
        val peerInfo = discovery.info
        val id = result.device.address
        val now = SystemClock.elapsedRealtime()
        peers.values.removeAll { now - it.seen > PEER_STALE_MS }
        val peer = peers[id]
        if (peer == null && peers.size >= 128) return
        if (peer == null) {
            peers[id] = Peer(result.device, peerToken, peerInfo, result.rssi, now, now)
            emit("peer", "id" to id, "info" to peerInfo, "rssi" to result.rssi)
        } else {
            val changed = !peer.info.contentEquals(peerInfo)
            peer.token = peerToken
            peer.info = peerInfo
            peer.rssi = result.rssi
            peer.seen = now
            if (changed || now - peer.reported >= PEER_REPORT_MS) {
                peer.reported = now
                emit("peer", "id" to id, "info" to peerInfo, "rssi" to result.rssi)
            }
        }
        if (mode == MODE_AUTO) scheduleAuto()
    }

    private fun scheduleAuto() {
        if (autoTask != null || target != null) return
        val current = session
        val task = Runnable {
            if (current == session && activeEpoch == requestedEpoch) {
                autoTask = null
                guarded { chooseAuto() }
            }
        }
        autoTask = task
        handler.postDelayed(task, AUTO_SETTLE_MS)
    }

    /** Picks the strongest recent peer; only the lower token connects, the other waits. */
    private fun chooseAuto() {
        if (!running || role != ROLE_NONE || target != null) return
        val now = SystemClock.elapsedRealtime()
        peers.values.removeAll { now - it.seen > PEER_STALE_MS }
        val best = peers.values.maxByOrNull { it.rssi } ?: return
        if (token < best.token) connect(best)
        else if (token == best.token && token != 0L) {
            token = 1L + random.nextInt(Int.MAX_VALUE)
            stopAdvertising(); startAdvertising()
        }
    }

    /** Without a working server, auto mode carries on as a client that never waits. */
    private fun hostUnavailable(reason: String) {
        if (mode == MODE_HOST) return fail(reason)
        stopAdvertising()
        peripheral.close()
        token = 0L
        chooseAuto()
    }

    private fun hostClaimed(value: Int) {
        state.connecting(); state.transportReady(ROLE_HOST)
        security = sessionKey?.let { SessionSecurity(it, true, serviceUuid!!, info) }
        mtu = value
        stopScan(); stopAdvertising(); emitState("connecting")
        val current = session
        connectTimeout = Runnable { if (current == session && !linked) lose("handshake_timeout") }
        handler.postDelayed(connectTimeout!!, CONNECT_TIMEOUT_MS)
    }
    private fun connect(peer: Peer) {
        val uuid = serviceUuid ?: return fail("service_missing")
        target = peer; attempts++
        state.connecting()
        stopScan(); stopAdvertising(); emitState("connecting")
        if (!central.connect(peer.device, uuid)) return retryConnect("connect_failed")
        val current = session
        val timeout = Runnable { if (current == session && central.active && !linked) guarded { retryConnect("connect_timeout") } }
        connectTimeout = timeout
        handler.postDelayed(timeout, CONNECT_TIMEOUT_MS)
    }
    /** Closes the attempt and tries again; after the last attempt, forgets the peer and searches again. */
    private fun retryConnect(reason: String) {
        val peer = target ?: return
        connectTimeout?.let { handler.removeCallbacks(it) }
        connectTimeout = null
        central.close()
        state.retry()
        mtu = 23
        channel.reset()
        security?.close(); security = null
        val current = session
        if (attempts < CONNECT_ATTEMPTS) {
            retryTask?.let { handler.removeCallbacks(it) }
            val task = Runnable {
                if (current == session && activeEpoch == requestedEpoch) {
                    retryTask = null
                    if (running && target === peer && !central.active) guarded { connect(peer) }
                }
            }
            retryTask = task
            handler.postDelayed(task, 400L * attempts)
            return
        }
        emit("error", "message" to reason)
        peers.remove(peer.device.address)
        target = null
        attempts = 0
        state.searching()
        if (mode == MODE_JOIN) {
            emitState("searching")
            startScan()
            return
        }
        emitState("searching")
        if (token != 0L) startAdvertising()
        startScan()
    }

    private fun clientGreeting() {
        security = sessionKey?.let { SessionSecurity(it, false, serviceUuid!!, info) }
        channel.enqueue(security?.begin() ?: info, hello = true)
    }

    private fun greet(peerInfo: ByteArray) {
        if (linked || role == ROLE_NONE) return lose("unexpected_hello")
        val secure = security
        if (secure != null) {
            val step = try { secure.receiveHello(peerInfo) }
                catch (_: java.security.GeneralSecurityException) { return lose("security_auth_failed") }
                catch (_: IllegalArgumentException) { return lose("security_auth_failed") }
            step.reply?.let { channel.enqueue(it, hello = true) }
            if (!running) return
            step.authenticatedInfo?.let {
                sessionKey?.fill(0); sessionKey = null
                admitConnected(it)
            }
            return
        }
        if (role == ROLE_HOST) {
            channel.enqueue(info, hello = true)
            if (!running) return
        }
        admitConnected(peerInfo)
    }

    private fun admitConnected(peerInfo: ByteArray) {
        connectTimeout?.let { handler.removeCallbacks(it) }; connectTimeout = null
        val admitted = synchronized(apiLock) {
            if (!emit("connected", "is_host" to (role == ROLE_HOST), "info" to peerInfo)) false
            else { state.connected(); true }
        }
        if (!admitted) return lose("event_queue_full")
        peers.clear()
        emitState("connected")
    }

    private fun emitState(state: String) { emit("state", "state" to state) }

    private fun emit(type: String, vararg values: Pair<String, Any>, terminal: Boolean = false): Boolean {
        val event = mutableMapOf<String, Any>("type" to type)
        for ((key, value) in values) event[key] = value
        synchronized(apiLock) {
            if (type != "status" && activeEpoch != requestedEpoch) return false
            if (overflow && !terminal) return false
            if (events.offer(event, terminal)) return true
            if (type == "peer" || type == "status" || terminal) return false
            if (!overflow) {
                overflow = true
                // Incoming data is failed synchronously by ReliableChannel; other
                // events may originate off-thread and therefore terminate on handler.
                if (type != "message") {
                    val epoch = activeEpoch
                    handler.post { if (epoch == activeEpoch && epoch == requestedEpoch && running) lose("event_queue_full") }
                }
            }
            return false
        }
    }
}
