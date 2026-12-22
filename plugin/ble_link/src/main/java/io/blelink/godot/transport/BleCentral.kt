package io.blelink.godot

import android.annotation.SuppressLint
import android.bluetooth.*
import android.content.Context
import android.os.Build
import java.util.UUID

@SuppressLint("MissingPermission")
internal class BleCentral(private val context: Context, private val post: (() -> Unit) -> Unit,
    private val onReady: () -> Unit, private val onMtu: (Int) -> Unit,
    private val onSubscribed: () -> Unit, private val onFrame: (ByteArray) -> Unit,
    private val onComplete: (Int) -> Unit, private val onFailure: (String) -> Unit) : FrameTransport {
    private var gatt: BluetoothGatt? = null
    private var clientRx: BluetoothGattCharacteristic? = null
    private var serviceUuid: UUID? = null
    val active get() = gatt != null
    private var generation = 0L
    private enum class Phase { CONNECTING, MTU, DISCOVERY, SUBSCRIBING, READY }
    private var phase = Phase.CONNECTING
    private fun discover(g: BluetoothGatt) {
        phase = Phase.DISCOVERY
        if (!g.discoverServices()) onFailure("discovery_failed")
    }
    fun connect(device: BluetoothDevice, uuid: UUID): Boolean {
        close()
        serviceUuid = uuid
        val current = generation
        val callback = object : BluetoothGattCallback() {
            override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
                post { if (current == generation && g == gatt) clientConnection(g, status, newState) }
            }

            override fun onServiceChanged(g: BluetoothGatt) {
                post { if (current == generation && g == gatt && phase == Phase.READY) onFailure("peer_left") }
            }

            override fun onMtuChanged(g: BluetoothGatt, value: Int, status: Int) {
                post {
                    if (current != generation || g != gatt) return@post
                    if (status == BluetoothGatt.GATT_SUCCESS) onMtu(value)
                    if (phase == Phase.MTU) discover(g)
                }
            }

            override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
                post { if (current == generation && g == gatt && phase == Phase.DISCOVERY) subscribe(g, status) }
            }

            override fun onDescriptorWrite(g: BluetoothGatt, descriptor: BluetoothGattDescriptor, status: Int) {
                post {
                    if (current != generation || g != gatt || descriptor.uuid != CCCD_UUID || phase != Phase.SUBSCRIBING) return@post
                    if (status != BluetoothGatt.GATT_SUCCESS) return@post onFailure("subscribe_failed_$status")
                    phase = Phase.READY
                    onSubscribed()
                }
            }

            override fun onCharacteristicWrite(g: BluetoothGatt, characteristic: BluetoothGattCharacteristic, status: Int) {
                post {
                    if (current != generation || g != gatt || characteristic.uuid != RX_UUID || phase != Phase.READY) return@post
                    onComplete(status)
                }
            }

            override fun onCharacteristicChanged(g: BluetoothGatt, characteristic: BluetoothGattCharacteristic, value: ByteArray) {
                val frame = value.copyOf()
                post { if (current == generation && g == gatt && characteristic.uuid == TX_UUID && phase == Phase.READY) onFrame(frame) }
            }

            @Deprecated("Called instead of the three-argument form before Android 13")
            override fun onCharacteristicChanged(g: BluetoothGatt, characteristic: BluetoothGattCharacteristic) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) return
                @Suppress("DEPRECATION")
                val frame = characteristic.value?.copyOf() ?: return
                post { if (current == generation && g == gatt && characteristic.uuid == TX_UUID && phase == Phase.READY) onFrame(frame) }
            }
        }
        // The link stays on the 1M PHY. On 2M, some controllers (a Samsung A30 linking to a OnePlus 10T) lose
        // the link to a supervision timeout at the next connection update, a few seconds in. A PHY change
        // needs both sides, so the central's preference holds; the peripheral's other links are untouched.
        gatt = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            device.connectGatt(context, false, callback, BluetoothDevice.TRANSPORT_LE, BluetoothDevice.PHY_LE_1M_MASK)
        } else {
            device.connectGatt(context, false, callback, BluetoothDevice.TRANSPORT_LE)
        }
        return gatt != null
    }
    private fun clientConnection(g: BluetoothGatt, status: Int, newState: Int) {
        if (newState == BluetoothProfile.STATE_CONNECTED && status == BluetoothGatt.GATT_SUCCESS) {
            if (phase != Phase.CONNECTING) return
            phase = Phase.MTU
            onReady()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                g.setPreferredPhy(BluetoothDevice.PHY_LE_1M_MASK, BluetoothDevice.PHY_LE_1M_MASK, BluetoothDevice.PHY_OPTION_NO_PREFERRED)
            }
            if (!g.requestMtu(517)) discover(g)
        } else if (newState == BluetoothProfile.STATE_DISCONNECTED || status != BluetoothGatt.GATT_SUCCESS) {
            onFailure(if (status == BluetoothGatt.GATT_SUCCESS) "peer_left" else "connect_failed_$status")
        }
    }

    private fun subscribe(g: BluetoothGatt, status: Int) {
        val service = if (status == BluetoothGatt.GATT_SUCCESS) g.getService(serviceUuid) else null
        val rx = service?.getCharacteristic(RX_UUID)
        val tx = service?.getCharacteristic(TX_UUID)
        val cccd = tx?.getDescriptor(CCCD_UUID)
        if (rx == null || cccd == null) return onFailure("service_missing")
        phase = Phase.SUBSCRIBING
        clientRx = rx
        if (!g.setCharacteristicNotification(tx, true)) return onFailure("notification_setup_failed")
        val written = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            g.writeDescriptor(cccd, BluetoothGattDescriptor.ENABLE_INDICATION_VALUE) == BluetoothStatusCodes.SUCCESS
        } else {
            @Suppress("DEPRECATION")
            cccd.value = BluetoothGattDescriptor.ENABLE_INDICATION_VALUE
            @Suppress("DEPRECATION")
            g.writeDescriptor(cccd)
        }
        if (!written) onFailure("subscribe_failed")
    }

    override fun submit(frame: ByteArray): Boolean {
        if (phase != Phase.READY) return false
        val g = gatt ?: return false
        val rx = clientRx ?: return false
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            g.writeCharacteristic(rx, frame, BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT) == BluetoothStatusCodes.SUCCESS
        } else {
            @Suppress("DEPRECATION")
            rx.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
            @Suppress("DEPRECATION")
            rx.value = frame
            @Suppress("DEPRECATION")
            g.writeCharacteristic(rx)
        }
    }

    fun close() {
        generation++
        phase = Phase.CONNECTING
        val old = gatt
        gatt = null; clientRx = null; serviceUuid = null
        old?.let {
            try { it.disconnect() } catch (_: Exception) {}
            try { it.close() } catch (_: Exception) {}
        }
    }
}
