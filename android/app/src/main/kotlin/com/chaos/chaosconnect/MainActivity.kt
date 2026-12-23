package com.chaos.chaosconnect

import android.Manifest
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothSocket
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.location.LocationManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.InputStream
import java.io.OutputStream
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * ChaosConnect 的标准经典蓝牙 SPP 载波。
 *
 * 设备侧(Chaos-Module supervisor/bridge/android_radio.inc)注册的是**私有 UUID**
 * 43434e31-0001-4a10-8000-4348414f5301、服务通道 19、最多 1 条连接;Android 侧按
 * 文档用公开的 createRfcommSocketToServiceRecord(UUID) 连接,由系统完成配对与安全连接,
 * 不反射隐藏的 classic L2CAP API。
 *
 * 这一层只管字节:把 socket 读到的裸流原样抛给 Dart,Dart 侧 FrameLink 负责切
 * “u32LE 长度 + WearPacket”的流帧。所以这里不做任何协议解析,也不解析分片。
 */
class MainActivity : FlutterActivity() {

    companion object {
        private const val CHANNEL = "com.chaos.chaosconnect/spp"
        private const val PERM_CODE = 0x5350
        private const val READ_CHUNK = 4096
        private const val BOND_TIMEOUT_MS = 60_000L
        private const val PAIR_TIMEOUT_MS = 30_000L
        private const val CONNECT_ATTEMPTS = 3
        private const val RETRY_DELAY_MS = 2_500L
        private const val CHAOS_UUID_TEXT = "43434e31-0001-4a10-8000-4348414f5301"
        private val CHAOS_UUID: UUID = UUID.fromString(CHAOS_UUID_TEXT)
    }

    private var channel: MethodChannel? = null
    private var bleLink: BleLink? = null
    private var socket: BluetoothSocket? = null
    private var input: InputStream? = null
    private var output: OutputStream? = null
    private val open = AtomicBoolean(false)
    private val io = Executors.newCachedThreadPool()
    private val main = Handler(Looper.getMainLooper())
    private var pendingPermissions: MethodChannel.Result? = null
    private var documentExports: DocumentExports? = null

    private val adapter: BluetoothAdapter?
        get() = (getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter

    private fun diag(message: String) {
        main.post { channel?.invokeMethod("log", message) }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        documentExports = DocumentExports(this, messenger, io)
        bleLink = BleLink(this, messenger) { requestBluetoothPermissions(it) }.also { it.attach() }
        val ch = MethodChannel(messenger, CHANNEL)
        channel = ch
        ch.setMethodCallHandler { call, result ->
            when (call.method) {
                "adapter" -> result.success(adapterState())
                "permissions" -> requestBluetoothPermissions(result)
                "bonded" -> bondedDevices(result)
                "settings" -> openBluetoothSettings(result)
                "discover" -> discover(
                    call.argument<Int>("timeoutMs") ?: 12000,
                    result,
                )
                "pair" -> pair(call.argument<String>("address").orEmpty(), result)
                "connect" -> connect(
                    call.argument<String>("address").orEmpty(),
                    call.argument<String>("uuid").orEmpty(),
                    result,
                )
                "send" -> send(call.argument<ByteArray>("bytes"), result)
                "close" -> { closeSilently(); result.success(null) }
                else -> result.notImplemented()
            }
        }
        diag("原生 SPP 初始化完成")
        diag("Android ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT})")
        diag(
            "权限 CONNECT=${granted(Manifest.permission.BLUETOOTH_CONNECT)} " +
                "SCAN=${granted(Manifest.permission.BLUETOOTH_SCAN)} " +
                "LOCATION=${granted(Manifest.permission.ACCESS_FINE_LOCATION)} " +
                "定位服务=${if (locationEnabled()) "开" else "关"}",
        )
    }

    private fun granted(permission: String): String =
        if (checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED) "有" else "无"

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (documentExports?.onActivityResult(requestCode, resultCode, data) != true) {
            super.onActivityResult(requestCode, resultCode, data)
        }
    }

    private fun neededBluetoothPermissions(): List<String> {
        val needed = mutableListOf<String>()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            if (checkSelfPermission(Manifest.permission.BLUETOOTH_CONNECT) != PackageManager.PERMISSION_GRANTED) {
                needed += Manifest.permission.BLUETOOTH_CONNECT
            }
            if (checkSelfPermission(Manifest.permission.BLUETOOTH_SCAN) != PackageManager.PERMISSION_GRANTED) {
                needed += Manifest.permission.BLUETOOTH_SCAN
            }
        } else {
            // Android 11 及以下的经典蓝牙发现依赖定位权限。
            if (checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) != PackageManager.PERMISSION_GRANTED) {
                needed += Manifest.permission.ACCESS_FINE_LOCATION
            }
        }
        return needed
    }

    private fun adapterState(): String {
        val a = adapter ?: return "unsupported"
        if (!a.isEnabled) return "off"
        if (neededBluetoothPermissions().isNotEmpty()) return "unauthorized"
        return "on"
    }

    private fun requestBluetoothPermissions(result: MethodChannel.Result) {
        val needed = neededBluetoothPermissions()
        if (needed.isEmpty()) {
            result.success(true)
            return
        }
        if (pendingPermissions != null) {
            result.error("busy", "已有权限请求在进行", null)
            return
        }
        pendingPermissions = result
        diag("请求蓝牙权限: ${needed.joinToString()}")
        requestPermissions(needed.toTypedArray(), PERM_CODE)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != PERM_CODE) return
        val r = pendingPermissions
        pendingPermissions = null
        val granted = grantResults.isNotEmpty() && grantResults.all { it == PackageManager.PERMISSION_GRANTED }
        diag("蓝牙权限结果: ${if (granted) "允许" else "拒绝"}")
        r?.success(granted)
    }

    private fun safeAddress(device: BluetoothDevice): String? =
        try { device.address } catch (_: SecurityException) { null }

    private fun safeName(device: BluetoothDevice): String? =
        try { device.name } catch (_: SecurityException) { null }

    private fun row(device: BluetoothDevice): Map<String, String> {
        val address = safeAddress(device) ?: ""
        return mapOf("address" to address, "name" to (safeName(device) ?: address))
    }

    /** SDP 缓存里有没有 ChaosConnect 的私有 SPP 服务。 */
    private fun isChaos(device: BluetoothDevice): Boolean = try {
        device.uuids?.any { it.uuid == CHAOS_UUID } == true
    } catch (_: SecurityException) {
        false
    }

    /** 只返回缓存里已经确认带 Chaos 服务的已配对设备。 */
    private fun bondedChaosNow(): List<Map<String, String>> {
        if (adapterState() != "on") return emptyList()
        return try {
            adapter?.bondedDevices?.filter { isChaos(it) }?.map { row(it) }.orEmpty()
        } catch (_: SecurityException) {
            emptyList()
        }
    }

    /**
     * 已配对设备列表。系统里配过耳机、车机等一堆设备，但对本应用有用的只有
     * 广播了 ChaosConnect SPP UUID 的手环。
     *
     * 刚配对完时 SDP 缓存可能还是空的，这时对未缓存的设备补一次
     * fetchUuidsWithSdp，等 ACTION_UUID 回来再过滤；超时 3 秒。
     */
    private fun bondedDevices(result: MethodChannel.Result) {
        if (adapterState() != "on") {
            result.success(emptyList<Map<String, String>>())
            return
        }
        val devices = try {
            adapter?.bondedDevices?.toList().orEmpty()
        } catch (_: SecurityException) {
            emptyList()
        }
        val known = devices.filter { isChaos(it) }.toMutableList()
        val pending = linkedMapOf<String, BluetoothDevice>()
        for (device in devices) {
            val address = safeAddress(device) ?: continue
            val cached = try { device.uuids } catch (_: SecurityException) { null }
            if (cached.isNullOrEmpty() && !isChaos(device)) pending[address] = device
        }
        if (pending.isEmpty()) {
            diag("已配对设备: 共 ${devices.size}，Chaos ${known.size}")
            result.success(known.map { row(it) })
            return
        }
        diag("已配对设备: 共 ${devices.size}，Chaos ${known.size}，待查 SDP ${pending.size}")

        var done = false
        var receiver: BroadcastReceiver? = null
        fun finish() {
            if (done) return
            done = true
            receiver?.let {
                try { unregisterReceiver(it) } catch (_: IllegalArgumentException) { /* 已经没了 */ }
            }
            receiver = null
            diag("Chaos 已配对设备: " + known.joinToString { safeName(it) ?: safeAddress(it) ?: "?" })
            result.success(known.map { row(it) })
        }

        receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                if (intent?.action != BluetoothDevice.ACTION_UUID) return
                val device: BluetoothDevice = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE, BluetoothDevice::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE)
                } ?: return
                val address = safeAddress(device) ?: return
                if (pending.remove(address) == null) return
                val uuids = intent.getParcelableArrayExtra(BluetoothDevice.EXTRA_UUID)
                val hasChaos = uuids?.any { (it as? ParcelUuid)?.uuid == CHAOS_UUID } == true
                if (hasChaos && known.none { safeAddress(it) == address }) known.add(device)
                if (pending.isEmpty()) finish()
            }
        }
        val listener = receiver!!
        try {
            registerReceiver(listener, IntentFilter(BluetoothDevice.ACTION_UUID))
        } catch (e: Exception) {
            finish()
            return
        }
        main.postDelayed({ finish() }, 3_000L)

        for ((address, device) in pending.entries.toList()) {
            val started = try {
                device.fetchUuidsWithSdp()
            } catch (_: SecurityException) {
                false
            }
            if (!started) pending.remove(address)
        }
        if (pending.isEmpty()) finish()
    }

    private fun openBluetoothSettings(result: MethodChannel.Result) {
        try {
            startActivity(
                Intent(Settings.ACTION_BLUETOOTH_SETTINGS)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
            result.success(true)
        } catch (e: Exception) {
            result.error("settings", e.message ?: "无法打开系统蓝牙设置", null)
        }
    }

    /** 搜索期间挂着的广播接收器与答复。一次只允许搜一轮。 */
    private var scanResult: MethodChannel.Result? = null
    private var scanReceiver: BroadcastReceiver? = null
    private var scanTimeout: Runnable? = null
    private var scanRawCount: Int = 0
    private val scanRaw = LinkedHashMap<String, BluetoothDevice>()
    private var scanFinishing = false

    private fun locationEnabled(): Boolean {
        val manager = getSystemService(Context.LOCATION_SERVICE) as? LocationManager ?: return false
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            manager.isLocationEnabled
        } else {
            @Suppress("DEPRECATION")
            manager.isProviderEnabled(LocationManager.GPS_PROVIDER) ||
                manager.isProviderEnabled(LocationManager.NETWORK_PROVIDER)
        }
    }

    private fun discover(timeoutMs: Int, result: MethodChannel.Result) {
        val a = adapter
        if (a == null) { result.error("unsupported", "本机没有蓝牙适配器", null); return }
        if (!a.isEnabled) { result.error("off", "蓝牙未开启", null); return }
        if (neededBluetoothPermissions().isNotEmpty()) {
            result.error("permission", "缺少蓝牙/定位权限", null)
            return
        }
        if (scanResult != null) { result.error("busy", "上一次搜索还没结束", null); return }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S && !locationEnabled()) {
            diag("经典蓝牙发现失败: 定位服务未开启")
            result.error("location", "请先打开系统定位服务，Android 11 及以下搜索蓝牙需要它", null)
            return
        }
        scanResult = result
        scanRawCount = 0
        scanRaw.clear()
        scanFinishing = false
        diag("开始经典蓝牙发现 (${timeoutMs}ms)，定位服务=${if (locationEnabled()) "开" else "关"}")

        // 搜到的设备按地址去重: 同一个手环会随着信号强弱被重复上报好几次。
        val found = LinkedHashMap<String, Map<String, Any>>()
        // 先把已配对且确认带 Chaos 服务的塞进去 —— 它们不会出现在 discovery 的广播里。
        for (d in bondedChaosNow()) {
            found[d["address"]!!] = mapOf(
                "address" to d["address"]!!,
                "name" to d["name"]!!,
                "paired" to true,
            )
        }

        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                if (intent?.action != BluetoothDevice.ACTION_FOUND) return
                val device: BluetoothDevice = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE, BluetoothDevice::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE)
                } ?: return
                val address = try { device.address } catch (e: SecurityException) { return }
                val extraName = intent.getStringExtra(BluetoothDevice.EXTRA_NAME)
                val name = extraName?.takeIf { it.isNotBlank() }
                    ?: try { device.name } catch (e: SecurityException) { null }
                    ?: address
                scanRawCount++
                scanRaw[address] = device
                if (scanRawCount <= 30) {
                    diag("ACTION_FOUND: name=$name addr=$address bond=${device.bondState}")
                }
                // 经典蓝牙发现会把耳机、车机、别人的手机全报上来。这里只留
                // 小米手环；已配对但不是 Chaos 的设备也已经由 bondedChaosNow 排除了。
                val looksLikeBand = name.startsWith("Xiaomi Smart Band", ignoreCase = true) ||
                    name.startsWith("Mi Band", ignoreCase = true)
                if (!looksLikeBand) {
                    if (scanRawCount <= 30) diag("过滤非手环: $name $address")
                    return
                }
                if (device.bondState == BluetoothDevice.BOND_BONDED && !isChaos(device)) return
                diag("发现手环: $name $address paired=${device.bondState == BluetoothDevice.BOND_BONDED}")
                found[address] = mapOf(
                    "address" to address,
                    "name" to name,
                    "paired" to (device.bondState == BluetoothDevice.BOND_BONDED),
                )
            }
        }
        scanReceiver = receiver
        registerReceiver(receiver, IntentFilter(BluetoothDevice.ACTION_FOUND))

        val finish = Runnable { finishDiscover(found.values.toList()) }
        scanTimeout = finish
        main.postDelayed(finish, timeoutMs.toLong())

        fun tryStart(attempt: Int) {
            if (scanResult == null) return
            var started = false
            try {
                a.cancelDiscovery()
                started = a.startDiscovery()
            } catch (e: Exception) {
                diag("startDiscovery 异常: ${e.message ?: e}")
            }
            diag("startDiscovery=$started (第 $attempt 次)")
            if (!started && attempt < 3) {
                main.postDelayed({ tryStart(attempt + 1) }, 400)
            } else if (!started) {
                finishDiscover(found.values.toList())
            }
        }
        // cancelDiscovery 是异步的，立刻 startDiscovery 偶尔会返回 false。
        main.postDelayed({ tryStart(1) }, 200)
    }

    private fun completeScan(result: MethodChannel.Result, peers: List<Map<String, Any>>) {
        scanResult = null
        scanFinishing = false
        scanRaw.clear()
        diag("经典蓝牙发现结束: 返回 ${peers.size} 台")
        result.success(peers)
    }

    private fun finishDiscover(peers: List<Map<String, Any>>) {
        if (scanFinishing) return
        val r = scanResult ?: return
        scanFinishing = true
        scanTimeout?.let { main.removeCallbacks(it) }
        scanTimeout = null
        scanReceiver?.let {
            try { unregisterReceiver(it) } catch (e: IllegalArgumentException) { /* 已经没了 */ }
        }
        scanReceiver = null
        try { adapter?.cancelDiscovery() } catch (e: SecurityException) { /* 权限没了 */ }
        diag("经典蓝牙发现结束: 原始 $scanRawCount 台，按名称保留 ${peers.size} 台")
        completeScan(r, peers)
    }
    private fun pair(address: String, result: MethodChannel.Result) {
        if (address.isEmpty()) { result.error("argument", "地址不能为空", null); return }
        val a = adapter
        if (a == null) { result.error("unsupported", "本机没有蓝牙适配器", null); return }
        try {
            val device = a.getRemoteDevice(address)
            diag("配对请求: $address 当前状态=${device.bondState}")
            if (device.bondState == BluetoothDevice.BOND_BONDED) { result.success(true); return }

            var done = false
            var receiver: BroadcastReceiver? = null
            var timeout: Runnable? = null
            fun finish(ok: Boolean, error: String? = null) {
                if (done) return
                done = true
                timeout?.let { main.removeCallbacks(it) }
                receiver?.let {
                    try { unregisterReceiver(it) } catch (_: IllegalArgumentException) { /* 已经没了 */ }
                }
                receiver = null
                diag("配对结束: ok=$ok error=${error ?: "无"}")
                if (error != null) result.error("bond", error, null) else result.success(ok)
            }

            receiver = object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) {
                    if (intent?.action != BluetoothDevice.ACTION_BOND_STATE_CHANGED) return
                    val changed: BluetoothDevice = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE, BluetoothDevice::class.java)
                    } else {
                        @Suppress("DEPRECATION")
                        intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE)
                    } ?: return
                    if (safeAddress(changed) != address) return
                    val state = intent.getIntExtra(BluetoothDevice.EXTRA_BOND_STATE, BluetoothDevice.ERROR)
                    diag("配对状态变化: $address -> $state")
                    when (state) {
                        BluetoothDevice.BOND_BONDING -> Unit
                        BluetoothDevice.BOND_BONDED -> finish(true)
                        else -> finish(
                            false,
                            "系统没有完成配对。请下拉通知栏确认蓝牙配对请求，" +
                                "或点「打开系统蓝牙设置」完成配对后再试。",
                        )
                    }
                }
            }
            val listener = receiver!!
            try {
                registerReceiver(listener, IntentFilter(BluetoothDevice.ACTION_BOND_STATE_CHANGED))
            } catch (e: Exception) {
                finish(false, "无法监听配对状态：${e.message ?: e}")
                return
            }
            timeout = Runnable {
                finish(
                    false,
                    "等待系统配对超时。请下拉通知栏确认蓝牙配对请求，" +
                        "或点「打开系统蓝牙设置」完成配对后再试。",
                )
            }
            main.postDelayed(timeout, PAIR_TIMEOUT_MS)

            // 手环可能已经先发起了 create_bond；这时不要重复发起，只等结果。
            val started = device.bondState == BluetoothDevice.BOND_BONDING || device.createBond()
            diag("发起配对: started=$started")
            if (!started) {
                finish(false, "无法发起系统配对。请到系统蓝牙设置里手动配对手环。")
            }
        } catch (e: SecurityException) {
            result.error("permission", "没有蓝牙配对权限", null)
        }
    }

    private fun connect(address: String, uuid: String, result: MethodChannel.Result) {
        if (address.isEmpty() || uuid.isEmpty()) {
            result.error("argument", "address 与 uuid 都不能为空", null)
            return
        }
        if (open.get()) {
            result.error("busy", "已经有一条 SPP 连接", null)
            return
        }
        val a = adapter
        if (a == null) { result.error("unsupported", "本机没有蓝牙适配器", null); return }
        if (!a.isEnabled) { result.error("off", "蓝牙未开启", null); return }
        diag("SPP 连接请求: $address")
        io.execute {
            try {
                val device = a.getRemoteDevice(address)
                // 手环停在"连接新手机"或尚未与这台手机配对时, 安全 RFCOMM 会直接失败
                // (read failed, socket might closed or timeout, read ret: -1)。
                // 先把手环正在等待的配对做完, 再开 SPP。
                if (!ensureBonded(a, device, BOND_TIMEOUT_MS)) {
                    diag("SPP 连接前配对未完成: $address")
                    main.post {
                        result.error(
                            "bond",
                            "手环还没完成系统蓝牙配对。请在手环「连接新手机」画面确认配对，" +
                                "或先到手机系统蓝牙设置里和手环配对后再重试。",
                            null,
                        )
                    }
                    return@execute
                }
                var lastError: Exception? = null
                for (attempt in 1..CONNECT_ATTEMPTS) {
                    if (open.get()) break
                    try {
                        // 搜过设备后残留的 discovery 会让 connect 变慢甚至失败。
                        try { a.cancelDiscovery() } catch (_: SecurityException) {}
                        diag("SPP 尝试 $attempt/$CONNECT_ATTEMPTS")
                        val socket = device.createRfcommSocketToServiceRecord(UUID.fromString(uuid))
                        // connect() 是阻塞调用, 必须在后台线程; 取消时由 closeSocket 打断。
                        socket.connect()
                        this.socket = socket
                        input = socket.inputStream
                        output = socket.outputStream
                        open.set(true)
                        diag("SPP 已连接: $address")
                        main.post { result.success(null) }
                        readLoop(socket)
                        return@execute
                    } catch (e: Exception) {
                        lastError = e
                        diag("SPP 连接失败 $attempt/$CONNECT_ATTEMPTS: ${e.message ?: e}")
                        closeSilently()
                        // 配对刚完成时 ChaosConnect 的 SPP 服务可能还没对外监听, 退避重试。
                        if (attempt < CONNECT_ATTEMPTS) {
                            try { Thread.sleep(RETRY_DELAY_MS) } catch (_: InterruptedException) { return@execute }
                        }
                    }
                }
                val detail = lastError?.message ?: lastError?.toString() ?: "未知错误"
                throw java.io.IOException(
                    "$detail（已重试 $CONNECT_ATTEMPTS 次）。请确认手环已退出「连接新手机」画面、" +
                        "Chaos 正在运行且 ChaosConnect 已启用。",
                )
            } catch (e: Exception) {
                closeSilently()
                main.post {
                    result.error("connect", e.message ?: e.toString(), null)
                }
            }
        }
    }

    /** 确保经典蓝牙已配对。手环处于配对画面时 createBond 会触发它弹确认框。 */
    private fun ensureBonded(
        adapter: BluetoothAdapter,
        device: BluetoothDevice,
        timeoutMs: Long,
    ): Boolean {
        return try {
            if (device.bondState == BluetoothDevice.BOND_BONDED) return true
            try { adapter.cancelDiscovery() } catch (_: SecurityException) {}
            val latch = CountDownLatch(1)
            val receiver = object : BroadcastReceiver() {
                override fun onReceive(context: Context?, intent: Intent?) {
                    if (intent?.action != BluetoothDevice.ACTION_BOND_STATE_CHANGED) return
                    val target = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE, BluetoothDevice::class.java)
                    } else {
                        @Suppress("DEPRECATION")
                        intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE)
                    } ?: return
                    val targetAddress = try { target.address } catch (_: SecurityException) { return }
                    if (!targetAddress.equals(device.address, ignoreCase = true)) return
                    val state = intent.getIntExtra(BluetoothDevice.EXTRA_BOND_STATE, BluetoothDevice.ERROR)
                    if (state != BluetoothDevice.BOND_BONDING) latch.countDown()
                }
            }
            registerReceiver(receiver, IntentFilter(BluetoothDevice.ACTION_BOND_STATE_CHANGED))
            try {
                if (!device.createBond() && device.bondState != BluetoothDevice.BOND_BONDED) {
                    return false
                }
                latch.await(timeoutMs, TimeUnit.MILLISECONDS)
                device.bondState == BluetoothDevice.BOND_BONDED
            } finally {
                try { unregisterReceiver(receiver) } catch (_: IllegalArgumentException) { /* 已经没了 */ }
            }
        } catch (_: Exception) {
            false
        }
    }

    private fun readLoop(socket: BluetoothSocket) {
        val buf = ByteArray(READ_CHUNK)
        try {
            while (open.get()) {
                val n = input?.read(buf) ?: -1
                if (n <= 0) break
                val data = buf.copyOf(n)
                main.post { channel?.invokeMethod("chunk", data) }
            }
        } catch (e: Exception) {
            main.post { channel?.invokeMethod("closed", e.message ?: "连接中断") }
        } finally {
            val wasOpen = open.getAndSet(false)
            closeSocketOnly(socket)
            if (wasOpen) main.post { channel?.invokeMethod("closed", "对端关闭") }
        }
    }

    private fun send(bytes: ByteArray?, result: MethodChannel.Result) {
        if (bytes == null || bytes.isEmpty()) { result.success(null); return }
        val target = output
        if (!open.get() || target == null) { result.error("closed", "载波未连接", null); return }
        io.execute {
            try {
                target.apply { write(bytes); flush() }
                main.post { result.success(null) }
            } catch (e: Exception) {
                main.post { result.error("write", e.message ?: e.toString(), null) }
            }
        }
    }

    private fun closeSocketOnly(s: BluetoothSocket) {
        try { s.close() } catch (_: Exception) {}
    }

    private fun closeSilently() {
        open.set(false)
        socket?.let { closeSocketOnly(it) }
        socket = null
        input = null
        output = null
    }

    override fun onDestroy() {
        closeSilently()
        bleLink?.dispose()
        bleLink = null
        documentExports?.close()
        documentExports = null
        io.shutdownNow()
        channel?.setMethodCallHandler(null)
        channel = null
        super.onDestroy()
    }
}
