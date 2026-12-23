package com.chaos.chaosconnect

import android.Manifest
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.UUID
import java.util.concurrent.Executors

/**
 * BLE V2 链路的最小实现（净室）。
 *
 * 只做三件事：扫描、建立 GATT 连接、在 FE95 服务的 005E/005F 上收发音节。
 * 认证（AuthKey 握手）在 [BleAuth] 里单独实现，本类不解析协议内容。
 *
 * 规格见 docs/CONNECT-TRANSPORTS.md。不复制第三方项目代码。
 */
class BleLink(
    context: Context,
    messenger: io.flutter.plugin.common.BinaryMessenger,
    private val permissionRequest: (MethodChannel.Result) -> Unit = { it.success(false) },
) {

    companion object {
        const val CHANNEL = "com.chaos.chaosconnect/ble"
        val SERVICE: UUID = UUID.fromString("0000fe95-0000-1000-8000-00805f9b34fb")
        val RX: UUID = UUID.fromString("0000005e-0000-1000-8000-00805f9b34fb")
        val TX: UUID = UUID.fromString("0000005f-0000-1000-8000-00805f9b34fb")
        val CCCD: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
        private const val NAME_PREFIX = "Xiaomi Smart Band 10 Pro"
    }

    private val appContext = context.applicationContext
    private val main = Handler(Looper.getMainLooper())
    private val channel = MethodChannel(messenger, CHANNEL)
    private val io = Executors.newSingleThreadExecutor()

    private val adapter: BluetoothAdapter?
        get() = (appContext.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter

    private fun diag(message: String) {
        main.post { channel.invokeMethod("log", message) }
    }

    private var scanner: android.bluetooth.le.BluetoothLeScanner? = null
    private var scanCallback: ScanCallback? = null
    private var scanResult: MethodChannel.Result? = null
    private var gatt: BluetoothGatt? = null
    private var rx: BluetoothGattCharacteristic? = null
    private var tx: BluetoothGattCharacteristic? = null
    private var pendingConnect: MethodChannel.Result? = null

    /** 协商后的 ATT MTU；默认 23，写入时按 mtu-3 分片。 */
    private var mtu = 23

    private data class PendingWrite(
        val chunks: List<ByteArray>,
        val result: MethodChannel.Result,
        var index: Int = 0,
    )

    /** GATT 一次只能有一笔写在途，分片与多帧写入都靠这个队列串起来。 */
    private val writes = ArrayDeque<PendingWrite>()
    private var writing = false

    fun attach() {
        channel.setMethodCallHandler(::onCall)
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        stopScan()
        close()
        io.shutdownNow()
    }

    private fun onCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "adapter" -> result.success(adapterState())
            "permissions" -> permissionRequest(result)
            "scan" -> scan(call.argument<Int>("timeoutMs") ?: 12000, result)
            "connect" -> connect(call.argument<String>("address").orEmpty(), result)
            "send" -> send(call.argument<ByteArray>("bytes"), result)
            "close" -> { close(); result.success(null) }
            else -> result.notImplemented()
        }
    }

    private fun adapterState(): String {
        val a = adapter ?: return "unsupported"
        if (!a.isEnabled) return "off"
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            appContext.checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            return "unauthorized"
        }
        return "on"
    }

    private fun hasPermissions(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return true
        return appContext.checkSelfPermission(Manifest.permission.BLUETOOTH_SCAN) ==
            PackageManager.PERMISSION_GRANTED &&
            appContext.checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) ==
            PackageManager.PERMISSION_GRANTED
    }

    private fun scan(timeoutMs: Int, result: MethodChannel.Result) {
        val a = adapter
        if (a == null) { result.error("unsupported", "本机没有蓝牙适配器", null); return }
        if (!a.isEnabled) { result.error("off", "蓝牙未开启", null); return }
        if (!hasPermissions()) { result.error("permission", "缺少 BLE 扫描/连接权限", null); return }
        if (scanResult != null) { result.error("busy", "上一次扫描还没结束", null); return }

        val found = LinkedHashMap<String, Map<String, Any>>()
        val done = Runnable { finishScan(found.values.toList()) }
        val callback = object : ScanCallback() {
            override fun onScanResult(callbackType: Int, r: ScanResult) {
                val device = r.device ?: return
                val address = try { device.address } catch (_: SecurityException) { return }
                val name = try { device.name } catch (_: SecurityException) { null } ?: r.scanRecord?.deviceName
                if (name == null || !name.startsWith(NAME_PREFIX)) return
                found[address] = mapOf("address" to address, "name" to name, "rssi" to r.rssi)
            }
            override fun onScanFailed(errorCode: Int) {
                finishScan(emptyList(), error = "扫描失败(code=$errorCode)")
            }
        }
        scanner = a.bluetoothLeScanner
        if (scanner == null) { result.error("off", "BLE 扫描不可用", null); return }
        scanResult = result
        scanCallback = callback
        diag("BLE 开始扫描 (${timeoutMs}ms)")
        main.postDelayed(done, timeoutMs.toLong())
        try {
            scanner?.startScan(null, ScanSettings.Builder()
                .setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY)
                .build(), callback)
        } catch (e: Exception) {
            finishScan(emptyList(), error = e.message)
        }
    }

    private fun finishScan(peers: List<Map<String, Any>>, error: String? = null) {
        val r = scanResult ?: return
        scanResult = null
        try { scanner?.stopScan(scanCallback) } catch (_: Exception) {}
        scanCallback = null
        diag("BLE 扫描结束: ${peers.size} 台${error?.let { "，错误 $it" } ?: ""}")
        if (error != null) r.error("scan", error, null) else r.success(peers)
    }

    private fun stopScan() {
        try { scanner?.stopScan(scanCallback) } catch (_: Exception) {}
        scanResult?.error("canceled", "扫描已取消", null)
        scanResult = null
        scanCallback = null
    }

    private fun connect(address: String, result: MethodChannel.Result) {
        val a = adapter
        if (a == null) { result.error("unsupported", "本机没有蓝牙适配器", null); return }
        if (!a.isEnabled) { result.error("off", "蓝牙未开启", null); return }
        if (!hasPermissions()) { result.error("permission", "缺少 BLE 权限", null); return }
        if (address.isEmpty()) { result.error("argument", "地址为空", null); return }
        if (gatt != null) { result.error("busy", "已经有一条 BLE 连接", null); return }
        diag("BLE 连接请求: $address")
        pendingConnect = result
        val device: BluetoothDevice = a.getRemoteDevice(address)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            gatt = device.connectGatt(appContext, false, gattCallback, BluetoothDevice.TRANSPORT_LE)
        } else {
            gatt = device.connectGatt(appContext, false, gattCallback)
        }
    }

    private val gattCallback = object : BluetoothGattCallback() {
        override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
            if (newState == BluetoothProfile.STATE_CONNECTED) {
                diag("BLE GATT 已连接，发现服务")
                g.discoverServices()
            } else {
                diag("BLE GATT 断开(status=$status)")
                failPending("BLE 连接断开(status=$status)")
                close()
                emitClosed("BLE 连接断开")
            }
        }

        override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
            if (status != BluetoothGatt.GATT_SUCCESS) {
                diag("BLE 服务发现失败($status)")
                failPending("服务发现失败($status)")
                return
            }
            val service = g.getService(SERVICE)
            if (service == null) {
                diag("BLE 设备没有 FE95 服务")
                failPending("设备没有 FE95 服务（BLE V1？）")
                return
            }
            rx = service.getCharacteristic(RX)
            tx = service.getCharacteristic(TX)
            if (rx == null || tx == null) {
                diag("BLE 缺少 005E/005F")
                failPending("缺少 005E/005F 特征值")
                return
            }
            g.setCharacteristicNotification(rx, true)
            val cccd = rx!!.getDescriptor(CCCD)
            if (cccd != null) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    g.writeDescriptor(cccd, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE)
                } else {
                    @Suppress("DEPRECATION")
                    run {
                        cccd.value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
                        g.writeDescriptor(cccd)
                    }
                }
            } else {
                try { g.requestMtu(247) } catch (_: Exception) {}
                succeedConnect()
            }
        }

        override fun onDescriptorWrite(g: BluetoothGatt, d: BluetoothGattDescriptor, status: Int) {
            if (status != BluetoothGatt.GATT_SUCCESS) {
                failPending("开启通知失败($status)")
                return
            }
            // MTU 协商是异步的；先放行连接，写入按当前 mtu 分片，协商完成后
            // 后续分片会自动变大。即使协商失败，默认 23 也能工作，只是慢些。
            try { g.requestMtu(247) } catch (_: Exception) {}
            succeedConnect()
        }

        override fun onMtuChanged(g: BluetoothGatt, newMtu: Int, status: Int) {
            if (status == BluetoothGatt.GATT_SUCCESS && newMtu > 23) mtu = newMtu
            diag("BLE MTU=$mtu status=$status")
        }

        override fun onCharacteristicWrite(
            g: BluetoothGatt,
            characteristic: BluetoothGattCharacteristic,
            status: Int,
        ) {
            writing = false
            val pending = writes.firstOrNull() ?: return
            if (status != BluetoothGatt.GATT_SUCCESS) {
                writes.removeFirst()
                diag("BLE 写入失败($status)")
                pending.result.error("write", "BLE 写入失败($status)", null)
            } else {
                pending.index++
            }
            writeNext()
        }

        override fun onCharacteristicChanged(
            g: BluetoothGatt,
            characteristic: BluetoothGattCharacteristic,
            value: ByteArray,
        ) {
            channel.invokeMethod("chunk", value)
        }

        @Deprecated("Deprecated in Java")
        override fun onCharacteristicChanged(g: BluetoothGatt, characteristic: BluetoothGattCharacteristic) {
            @Suppress("DEPRECATION")
            channel.invokeMethod("chunk", characteristic.value)
        }
    }

    private fun succeedConnect() {
        val r = pendingConnect ?: return
        pendingConnect = null
        main.post { r.success(null) }
    }

    private fun failPending(message: String) {
        val r = pendingConnect ?: return
        pendingConnect = null
        main.post { r.error("connect", message, null) }
    }

    private fun emitClosed(reason: String) {
        main.post { channel.invokeMethod("closed", reason) }
    }

    private fun send(bytes: ByteArray?, result: MethodChannel.Result) {
        if (bytes == null || bytes.isEmpty()) { result.success(null); return }
        if (gatt == null || tx == null || pendingConnect != null) {
            result.error("closed", "BLE 尚未连接", null); return
        }
        // 一次 characteristic 写最多 MTU-3 字节；大帧必须按顺序切片，
        // 手环侧用 a5a5 长度字段重组。
        val size = (mtu - 3).coerceAtLeast(20)
        val chunks = ArrayList<ByteArray>((bytes.size + size - 1) / size)
        var offset = 0
        while (offset < bytes.size) {
            val end = minOf(offset + size, bytes.size)
            chunks.add(bytes.copyOfRange(offset, end))
            offset = end
        }
        writes.addLast(PendingWrite(chunks, result))
        writeNext()
    }

    private fun writeNext() {
        if (writing) return
        val pending = writes.firstOrNull() ?: return
        val g = gatt
        val c = tx
        if (g == null || c == null) {
            failWrites("BLE 写入中断：连接已关闭")
            return
        }
        if (pending.index >= pending.chunks.size) {
            writes.removeFirst()
            pending.result.success(null)
            writeNext()
            return
        }
        val chunk = pending.chunks[pending.index]
        writing = true
        val started = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                g.writeCharacteristic(c, chunk, BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT) ==
                    BluetoothGatt.GATT_SUCCESS
            } else {
                @Suppress("DEPRECATION")
                run {
                    c.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
                    c.value = chunk
                    g.writeCharacteristic(c)
                }
            }
        } catch (_: Exception) {
            false
        }
        if (!started) {
            writing = false
            writes.removeFirst()
            diag("BLE 写入被拒绝")
            pending.result.error("write", "BLE 写入被拒绝", null)
            writeNext()
        }
    }

    private fun failWrites(message: String) {
        writing = false
        while (writes.isNotEmpty()) {
            writes.removeFirst().result.error("closed", message, null)
        }
    }

    private fun close() {
        failWrites("连接已关闭")
        val g = gatt ?: return
        gatt = null
        rx = null
        tx = null
        failPending("连接已关闭")
        try { g.disconnect() } catch (_: Exception) {}
        try { g.close() } catch (_: Exception) {}
    }
}
