package com.example.playeragent.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import com.example.playeragent.MainActivity
import com.example.playeragent.R
import com.example.playeragent.StartupGuard
import com.example.playeragent.ble.BleAdvertiserManager
import com.example.playeragent.ble.BleGattServerManager
import com.example.playeragent.ble.BleHealthSnapshot
import com.example.playeragent.ble.MultiControllerPolicy
import com.example.playeragent.ble.BleHealthState
import com.example.playeragent.history.PlaybackHistoryMonitor
import com.example.playeragent.logging.LogConfig
import com.example.playeragent.logging.LogBuffer
import com.example.playeragent.media.QrcDirectoryWatcher
import com.example.playeragent.media.QrcIncrementalPrebuildManager
import com.example.playeragent.media.QrcMaintenanceCoordinator
import com.example.playeragent.media.QrcWatcherStatus
import com.example.playeragent.media.MaintenanceTaskType
import com.example.playeragent.media.PlayerAgentExecutionHub
import com.example.playeragent.ui.ForegroundNotificationUiState
import com.example.playeragent.ui.PlayerAgentUiStateMapper
import com.example.playeragent.ui.resolve

class PlayerAgentForegroundService : Service() {

    private val mainHandler = Handler(Looper.getMainLooper())
    private val logBroadcastLock = Any()
    private val pendingLogBroadcasts = ArrayDeque<String>()
    private var logBroadcastScheduled = false
    private var droppedLogBroadcastCount = 0
    private val flushLogBroadcastRunnable = Runnable { flushLogBroadcasts() }
    private var bluetoothAdapter: BluetoothAdapter? = null
    private var advertiserManager: BleAdvertiserManager? = null
    private var gattServerManager: BleGattServerManager? = null
    private var playbackHistoryMonitor: PlaybackHistoryMonitor? = null
    private var qrcIncrementalPrebuildManager: QrcIncrementalPrebuildManager? = null
    private var qrcDirectoryWatcher: QrcDirectoryWatcher? = null
    private var executionHub: PlayerAgentExecutionHub? = null
    private var foregroundPromoted = false
    @Volatile
    private var serviceStopping = false
    @Volatile
    private var bluetoothAvailable = false
    private var recoverRunnable: Runnable? = null
    private var bleHealthWatchdogRunnable: Runnable? = null
    @Volatile
    private var bleRecovering = false
    @Volatile
    private var lastBleRecoveryAtMs = 0L
    @Volatile
    private var bleRecoveryCount = 0
    @Volatile
    private var lastPublishedBleHealthState: BleHealthState? = null
    private var lastNotificationUiState: ForegroundNotificationUiState? = null
    private val bluetoothStateReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action != BluetoothAdapter.ACTION_STATE_CHANGED) {
                return
            }
            val state = intent.getIntExtra(
                BluetoothAdapter.EXTRA_STATE,
                BluetoothAdapter.ERROR
            )
            handleBluetoothStateChanged(state)
        }
    }

    override fun onCreate() {
        super.onCreate()
        StartupGuard.markServiceOnCreate(::log)
        serviceStopping = false
        createNotificationChannel()
        try {
            startForeground(NOTIFICATION_ID, createNotification(BleHealthState.STARTING))
        } catch (error: SecurityException) {
            Log.w(TAG, "[ControlServiceAutoStart] failed reason=foreground_permission_denied", error)
            stopSelf()
            return
        }
        foregroundPromoted = true
        running = true
        executionHub = PlayerAgentExecutionHub("PlayerAgent")
        registerReceiver(
            bluetoothStateReceiver,
            IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED)
        )
        log("Foreground service started")
        startPlaybackHistoryMonitor()
        startBleHealthWatchdog()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (!foregroundPromoted) {
            stopSelf(startId)
            return START_NOT_STICKY
        }
        when (intent?.action) {
            ACTION_STOP_SERVICE -> stopSelf()
            ACTION_STOP_QRC_WATCHER -> stopQrcWatcher()
            ACTION_START_QRC_WATCHER -> startQrcWatcher()
            ACTION_RECOVER_BLE_STACK -> recoverBleStack("manual debug", respectCooldown = false)
            ACTION_SECONDARY_PACING -> {
                if (applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE != 0) {
                    val mode = com.example.playeragent.ble.SecondaryPacer.Mode.entries
                        .firstOrNull { it.name == intent.getStringExtra("mode") }
                    val queue = gattServerManager?.notifyQueue
                    if (mode != null && queue != null) {
                        queue.setSecondaryMode(mode)
                        log("[SecondaryPacing] requested=$mode")
                    } else log("[SecondaryPacing] ignored invalid mode or inactive server")
                }
            }
            ACTION_DUMP_BLE_DIAGNOSTICS -> logBleDiagnostics("debug dump")
            ACTION_REFRESH_CURRENT_LYRIC -> refreshCurrentLyric()
            else -> {
                startPlaybackHistoryMonitor()
                scheduleDefaultStartupWork()
            }
        }
        StartupGuard.markServiceOnStartCommandReturnFast(::log)
        return START_STICKY
    }

    override fun onDestroy() {
        running = false
        serviceStopping = true
        mainHandler.removeCallbacksAndMessages(null)
        if (!foregroundPromoted) {
            super.onDestroy()
            return
        }
        bleHealthWatchdogRunnable = null
        runCatching { unregisterReceiver(bluetoothStateReceiver) }
        stopPlaybackHistoryMonitor()
        stopQrcWatcher()
        advertiserManager?.stopAdvertising()
        advertiserManager = null
        gattServerManager?.close("service destroyed")
        gattServerManager = null
        executionHub?.close()
        executionHub = null
        publishBleHealthSnapshot("service destroyed")
        log("Foreground service stopped")
        flushLogBroadcasts()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onTrimMemory(level: Int) {
        gattServerManager?.onTrimMemory(level)
        super.onTrimMemory(level)
    }

    private fun ensureBleStackStarted(reason: String, forceRebuild: Boolean = false): Boolean {
        log("[BLE-RECOVERY] ensure start reason=$reason")
        return try {
            initializeBluetooth(reason = reason, forceRebuild = forceRebuild)
            true
        } catch (error: SecurityException) {
            bluetoothAvailable = false
            log("[BLE-RECOVERY] failed reason=permission_denied trigger=$reason")
            false
        }
    }

    private fun startPlaybackHistoryMonitor() {
        val existing = playbackHistoryMonitor
        if (existing != null) {
            return
        }
        playbackHistoryMonitor = PlaybackHistoryMonitor(
            context = this,
            logger = ::log,
            executionHub = executionHub
        ).also {
            it.start()
        }
    }

    private fun stopPlaybackHistoryMonitor() {
        playbackHistoryMonitor?.stop()
        playbackHistoryMonitor = null
    }

    private fun scheduleDefaultStartupWork() {
        mainHandler.post {
            if (serviceStopping) {
                return@post
            }
            ensureBleStackStarted("service start")
            startQrcWatcher()
            log("[QrcWatcher] startup auto watcher enabled")
            log("[LyricWarmup] startup auto warmup disabled; use Debug Tools manual warmup")
        }
    }

    private fun initializeBluetooth(
        reason: String = "initialize",
        forceRebuild: Boolean = false
    ) {
        val bluetoothManager = getSystemService(BluetoothManager::class.java)
        val adapter = bluetoothManager?.adapter

        if (adapter == null) {
            log("BluetoothAdapter not available")
            return
        }

        bluetoothAdapter = adapter
        log("Bluetooth initialized")

        val hasBle = packageManager.hasSystemFeature(PackageManager.FEATURE_BLUETOOTH_LE)
        log("BLE supported: $hasBle")
        if (!hasBle) {
            return
        }

        if (!hasBluetoothRuntimePermissions()) {
            log("Missing Bluetooth runtime permission")
            log("[ControlServiceAutoStart] failed reason=permission_missing")
            publishBleHealthSnapshot("permission_missing")
            return
        }

        if (!adapter.isEnabled) {
            log("Bluetooth is disabled")
            bluetoothAvailable = false
            publishBleHealthSnapshot("bluetooth_disabled")
            return
        }
        bluetoothAvailable = true

        val advertisingSupported = adapter.isMultipleAdvertisementSupported
        log("BLE advertising supported: $advertisingSupported")

        logBleDiagnostics("before ensureBleStackStarted reason=$reason")

        if (forceRebuild) {
            log("[BLE-RECOVERY] close stale gatt server")
            advertiserManager?.stopAdvertising()
            advertiserManager = null
            gattServerManager?.close("force rebuild reason=$reason")
            gattServerManager = null
        }

        val existingGattServerManager = gattServerManager
        if (existingGattServerManager == null) {
            log("[BLE-RECOVERY] open gatt server")
            val manager = BleGattServerManager(
                context = this,
                bluetoothManager = bluetoothManager,
                logger = ::log,
                transientLogger = ::logLocalOnly,
                verboseLogger = ::logVerbose,
                advertisingStateProvider = {
                    advertiserManager?.getAdvertisingState()?.name ?: "none"
                },
                onAllClientsDisconnected = ::handleAllClientsDisconnected,
                onControllerConnectionCountChanged = ::handleControllerConnectionCountChanged,
                onPlaybackUiState = ::publishPlaybackUiState,
                executionHub = executionHub ?: PlayerAgentExecutionHub("PlayerAgent").also {
                    executionHub = it
                }
            )
            if (manager.start()) {
                gattServerManager = manager
                log("[BLE-RECOVERY] add service")
            } else {
                manager.close("GATT open failed")
            }
        } else if (!existingGattServerManager.isStarted()) {
            log("[BLE-RECOVERY] restart existing gatt server")
            existingGattServerManager.start()
        } else {
            log("[BleGattServer] already started")
            logVerbose("GATT server already running; initialization skipped")
        }

        if (!advertisingSupported) {
            log("BLE advertising not supported")
            return
        }

        val existingAdvertiserManager = advertiserManager
        if (existingAdvertiserManager == null) {
            log("[BLE-RECOVERY] start advertising")
            advertiserManager = BleAdvertiserManager(
                context = this,
                bluetoothAdapter = adapter,
                logger = ::log
            ).also {
                it.startAdvertising()
            }
        } else if (!existingAdvertiserManager.isAdvertising()) {
            log("[BLE-RECOVERY] start advertising")
            existingAdvertiserManager.startAdvertising()
        } else {
            logVerbose("BLE advertising already running; initialization skipped")
        }
        logBleDiagnostics("after ensureBleStackStarted reason=$reason")
        publishBleHealthSnapshot("ensureBleStackStarted reason=$reason")
    }

    private fun handleBluetoothStateChanged(state: Int) {
        val name = when (state) {
            BluetoothAdapter.STATE_TURNING_OFF -> "TURNING_OFF"
            BluetoothAdapter.STATE_OFF -> "OFF"
            BluetoothAdapter.STATE_TURNING_ON -> "TURNING_ON"
            BluetoothAdapter.STATE_ON -> "ON"
            else -> "UNKNOWN_$state"
        }
        log("[BT-STATE] state=$name")
        when (state) {
            BluetoothAdapter.STATE_TURNING_OFF,
            BluetoothAdapter.STATE_OFF -> handleBluetoothUnavailable()
            BluetoothAdapter.STATE_ON -> scheduleBleRecovery("bluetooth state on")
        }
    }

    private fun handleBluetoothUnavailable() {
        bluetoothAvailable = false
        recoverRunnable?.let { mainHandler.removeCallbacks(it) }
        recoverRunnable = null
        log("[BLE-RECOVERY] bluetooth off, clearing runtime state")
        gattServerManager?.close("bluetooth off")
        gattServerManager = null
        advertiserManager?.forceMarkStopped("bluetooth off")
        advertiserManager = null
        logBleDiagnostics("bluetooth off")
        publishBleHealthSnapshot("bluetooth off")
    }

    private fun scheduleBleRecovery(reason: String) {
        if (serviceStopping) {
            log("[BLE-RECOVERY] schedule skipped reason=service stopping")
            return
        }
        recoverRunnable?.let { mainHandler.removeCallbacks(it) }
        val runnable = Runnable {
            recoverRunnable = null
            recoverBleStack(reason, respectCooldown = false)
        }
        recoverRunnable = runnable
        log("[BLE-RECOVERY] scheduled reason=$reason")
        mainHandler.postDelayed(runnable, BLE_RECOVERY_DELAY_MS)
    }

    private fun recoverBleStack(reason: String, respectCooldown: Boolean = false) {
        try {
            recoverBleStackWithPermissions(reason, respectCooldown)
        } catch (error: SecurityException) {
            bluetoothAvailable = false
            bleRecovering = false
            log("[BLE-RECOVERY] failed reason=permission_denied trigger=$reason")
        }
    }

    private fun recoverBleStackWithPermissions(reason: String, respectCooldown: Boolean) {
        if (serviceStopping) {
            log("[BLE-RECOVERY] skipped reason=service stopping")
            return
        }
        if (!hasBluetoothRuntimePermissions()) {
            log("[BLE-RECOVERY] skipped reason=permission_missing trigger=$reason")
            return
        }
        val now = SystemClock.elapsedRealtime()
        if (respectCooldown && lastBleRecoveryAtMs > 0L &&
            now - lastBleRecoveryAtMs < BLE_RECOVERY_COOLDOWN_MS
        ) {
            val remainingMs = BLE_RECOVERY_COOLDOWN_MS - (now - lastBleRecoveryAtMs)
            log("[BleHealth] recover skip reason=cooldown remainingMs=$remainingMs trigger=$reason")
            publishBleHealthSnapshot("recover cooldown")
            return
        }
        val adapter = bluetoothAdapter ?: getSystemService(BluetoothManager::class.java)?.adapter
        if (adapter == null || !adapter.isEnabled) {
            log("[BLE-RECOVERY] skipped reason=bluetooth disabled")
            publishBleHealthSnapshot("recover skipped bluetooth disabled")
            return
        }
        bluetoothAvailable = true
        bleRecovering = true
        lastBleRecoveryAtMs = now
        bleRecoveryCount += 1
        val startMs = SystemClock.elapsedRealtime()
        log("[BleHealth] recover start reason=$reason")
        publishBleHealthSnapshot("recovering reason=$reason")
        log("[BLE-RECOVERY] start reason=$reason")
        logBleDiagnostics("before recovery reason=$reason")
        if (!ensureBleStackStarted(reason = reason, forceRebuild = true)) {
            bleRecovering = false
            return
        }
        bleRecovering = false
        val success = gattServerManager?.isServerReady() == true
        log("[BLE-RECOVERY] done")
        log("[BleHealth] recover done success=$success costMs=${SystemClock.elapsedRealtime() - startMs}")
        logBleDiagnostics("after recovery reason=$reason")
        publishBleHealthSnapshot("recover done reason=$reason")
    }

    private fun startBleHealthWatchdog() {
        if (bleHealthWatchdogRunnable != null) {
            return
        }
        val runnable = object : Runnable {
            override fun run() {
                if (!serviceStopping) {
                    runBleHealthWatchdog()
                    mainHandler.postDelayed(this, BLE_HEALTH_WATCHDOG_INTERVAL_MS)
                }
            }
        }
        bleHealthWatchdogRunnable = runnable
        mainHandler.postDelayed(runnable, BLE_HEALTH_WATCHDOG_INTERVAL_MS)
    }

    private fun runBleHealthWatchdog() {
        val snapshot = publishBleHealthSnapshot("watchdog")
        if (serviceStopping) {
            return
        }
        if (!bluetoothAvailable || bluetoothEnabledOrNull() != true) {
            return
        }
        val manager = gattServerManager
        if (manager == null || !snapshot.gattStarted || snapshot.gattState != "READY") {
            log("[BleHealth] watchdog action=recover_gatt reason=gatt_not_ready")
            recoverBleStack("gatt_not_ready", respectCooldown = true)
            return
        }

        if (snapshot.connectedCount == 0 && snapshot.subscribedCount > 0) {
            manager.clearStaleSubscribers("connected_empty_subscribed_non_empty")
            log(
                "[BleHealth] watchdog action=clear_stale_subscribers " +
                    "reason=connected_empty_subscribed_non_empty"
            )
            restartAdvertisingFromWatchdog("connected_empty_subscribed_non_empty")
            publishBleHealthSnapshot("stale subscribers cleared")
            return
        }

        if (snapshot.connectedCount == 0 &&
            !snapshot.advertisingState.equals("STARTED", ignoreCase = true)
        ) {
            restartAdvertisingFromWatchdog("advertising_not_started")
            return
        }

        if (snapshot.subscribedCount > 0 &&
            manager.notifyFailureCount() >= NOTIFY_FAILURE_RECOVERY_THRESHOLD
        ) {
            val failingAddresses = manager.failingSubscriberAddresses(
                NOTIFY_FAILURE_RECOVERY_THRESHOLD
            )
            if (failingAddresses.isNotEmpty()) {
                val isolated = manager.disconnectSubscribers(
                    failingAddresses,
                    "notify_failures"
                )
                log(
                    "[BleHealth] watchdog action=isolate_unhealthy_controllers " +
                        "count=$isolated remaining=${snapshot.subscribedCount - isolated}"
                )
                publishBleHealthSnapshot("unhealthy controller isolated")
                return
            }
        }

        if (snapshot.subscribedCount > 0) {
            val probed = manager.probeStaleSubscribers(
                staleAfterMs = SUBSCRIBED_STALE_PROBE_MS,
                minimumProbeIntervalMs = SUBSCRIBED_PROBE_MIN_INTERVAL_MS
            )
            if (probed > 0) {
                log(
                    "[BleHealth] watchdog action=probe_silent_subscribers " +
                        "count=$probed ageMs>=$SUBSCRIBED_STALE_PROBE_MS"
                )
                publishBleHealthSnapshot("silent subscribers probed")
                return
            }
        }

        if (snapshot.subscribedCount > 0 &&
            manager.hasAnyStaleSubscriber(SUBSCRIBED_SUSPECT_MS)
        ) {
            log("[BleHealth] state=SUSPECT reason=no_success_heartbeat ageMs>=$SUBSCRIBED_SUSPECT_MS")
            publishBleHealthSnapshot("subscribed suspect")
        }
    }

    private fun restartAdvertisingFromWatchdog(reason: String) {
        val advertiser = advertiserManager
        if (advertiser == null) {
            log("[BleHealth] watchdog action=recover_gatt reason=advertiser_unavailable")
            recoverBleStack("advertiser_unavailable", respectCooldown = true)
            return
        }
        log("[BleHealth] watchdog action=restart_advertising reason=$reason")
        advertiser.restartAdvertising("watchdog $reason")
        mainHandler.postDelayed(
            { publishBleHealthSnapshot("advertising restart reason=$reason") },
            ADVERTISING_RESTORE_DIAG_DELAY_MS
        )
    }

    private fun publishBleHealthSnapshot(reason: String): BleHealthSnapshot {
        val snapshot = buildBleHealthSnapshot(reason)
        latestBleHealthSnapshot = snapshot
        if (lastPublishedBleHealthState != snapshot.healthState) {
            lastPublishedBleHealthState = snapshot.healthState
            log("[BleHealth] state=${snapshot.healthState} reason=${snapshot.reason ?: reason}")
        }
        updateForegroundNotification(snapshot.healthState)
        return snapshot
    }

    private fun buildBleHealthSnapshot(reason: String): BleHealthSnapshot {
        val manager = gattServerManager
        val advertisingState = advertiserManager?.getAdvertisingState()?.name ?: "none"
        if (!running || serviceStopping) {
            return BleHealthSnapshot.stopped(reason)
        }
        if (manager != null) {
            return manager.healthSnapshot(
                serviceRunning = true,
                advertisingState = advertisingState,
                lastRecoveryAt = lastBleRecoveryAtMs,
                recoveryCount = bleRecoveryCount,
                recovering = bleRecovering,
                reason = reason
            )
        }
        val state = when {
            bleRecovering -> BleHealthState.RECOVERING
            !bluetoothAvailable && bluetoothEnabledOrNull() == false -> BleHealthState.ERROR
            else -> BleHealthState.STARTING
        }
        return BleHealthSnapshot(
            healthState = state,
            serviceRunning = true,
            gattStarted = false,
            gattState = "none",
            advertisingState = advertisingState,
            connectedCount = 0,
            subscribedCount = 0,
            notificationInFlight = 0,
            pendingJobs = 0,
            lastCommandSuccessAt = 0L,
            lastNotifySuccessAt = 0L,
            lastNotifyFailureAt = 0L,
            notifyFailureCount = 0,
            lastRecoveryAt = lastBleRecoveryAtMs,
            recoveryCount = bleRecoveryCount,
            reason = reason
        )
    }

    private fun logBleDiagnostics(reason: String) {
        val gattSnapshot = gattServerManager?.snapshot()
        val advertiserSnapshot = advertiserManager?.snapshot()
        val watcher = qrcDirectoryWatcher
        log(
            "[BLE-DIAG] reason=$reason " +
                "bluetoothEnabled=${bluetoothEnabledOrNull() ?: false} " +
                "bluetoothAvailable=$bluetoothAvailable " +
                "gattState=${gattSnapshot?.serverState ?: "none"} " +
                "gattStarted=${gattSnapshot?.started ?: false} " +
                "advertisingState=${advertiserSnapshot?.state ?: "none"} " +
                "connectedDevices=${gattSnapshot?.connectedDevices ?: emptyList<String>()} " +
                "subscribedDevices=${gattSnapshot?.subscribedDevices ?: emptyList<String>()} " +
                "notificationInFlight=${gattSnapshot?.notificationInFlight ?: false} " +
                "pendingJobs=${gattSnapshot?.pendingJobs ?: 0} " +
                "activeJob=${gattSnapshot?.activeJob} " +
                "pendingShortMessages=${gattSnapshot?.pendingShortMessages ?: 0} " +
                "watcherRunning=${watcher != null}"
        )
        val health = publishBleHealthSnapshot("diagnostics reason=$reason")
        log(
            "[BLE-DIAG] healthState=${health.healthState} " +
                "notifyFailures=${health.notifyFailureCount} " +
                "lastCommandSuccessAt=${health.lastCommandSuccessAt} " +
                "lastNotifySuccessAt=${health.lastNotifySuccessAt} " +
                "lastRecoveryAt=${health.lastRecoveryAt} " +
                "recoveryCount=${health.recoveryCount}"
        )
    }

    private fun handleAllClientsDisconnected(reason: String) {
        val advertiser = advertiserManager
        val snapshot = advertiser?.snapshot()
        log(
            "[BLE-DIAG] all clients disconnected reason=$reason " +
                "advertisingState=${snapshot?.state ?: "none"} " +
                "restartPending=${snapshot?.restartPending ?: false}"
        )
        if (serviceStopping) {
            log("[BLE-ADV] restart skipped reason=service stopping")
            return
        }
        if (advertiser == null) {
            log("[BLE-ADV] restart skipped reason=advertiser unavailable")
            return
        }
        advertiser.restartAdvertising(reason)
        publishBleHealthSnapshot("all clients disconnected")
        mainHandler.postDelayed(
            {
                log(
                    "[BLE-DIAG] advertising restored " +
                        "state=${advertiser.getAdvertisingState()}"
                )
            },
            ADVERTISING_RESTORE_DIAG_DELAY_MS
        )
    }

    private fun handleControllerConnectionCountChanged(connectedCount: Int) {
        mainHandler.post {
            if (serviceStopping || !bluetoothAvailable || bluetoothAdapter?.isEnabled != true) {
                return@post
            }
            val advertiser = advertiserManager ?: return@post
            when {
                !MultiControllerPolicy.hasConnectionCapacity(connectedCount) -> {
                    log(
                        "[BLE-ADV] stop reason=controller capacity full " +
                            "connected=$connectedCount"
                    )
                    advertiser.stopAdvertising()
                }
                connectedCount > 0 -> {
                    log(
                        "[BLE-ADV] refresh reason=controller capacity available " +
                            "connected=$connectedCount"
                    )
                    // Some vendor stacks silently stop legacy connectable
                    // advertising after the first central connects. Refreshing
                    // only at the 0 -> 1 / 2 -> 1 boundary keeps the remaining
                    // slot discoverable without touching the GATT connection.
                    advertiser.restartAdvertising("controller capacity available")
                }
            }
        }
    }

    private fun startQrcWatcher() {
        val manager = qrcIncrementalPrebuildManager ?: QrcIncrementalPrebuildManager(
            context = this,
            logger = ::log,
            statusListener = ::publishQrcWatcherStatus,
            currentTrackProvider = {
                gattServerManager?.currentTrackSnapshot()
            },
            onIncrementalLyricsReady = { ready ->
                gattServerManager?.handleIncrementalLyricsReady(ready)
            },
            onBatchProcessed = { groups ->
                if (groups.isNotEmpty()) {
                    gattServerManager?.notifyLyricIncrementalBatchDone(groups)
                    val handled = gattServerManager?.retryCurrentLyricsFromWatcher(
                        "qrc watcher generation changed"
                    ) == true
                    if (handled) {
                        log("[LyricRetry] watcher retry requested groups=${groups.size}")
                    } else {
                        log("[LyricRetry] watcher retry skipped groups=${groups.size}")
                    }
                }
            },
            executionHub = executionHub
        ).also {
            qrcIncrementalPrebuildManager = it
        }
        val watcher = qrcDirectoryWatcher ?: QrcDirectoryWatcher(
            context = this,
            incrementalPrebuildManager = manager,
            logger = ::log,
            statusListener = ::publishQrcWatcherStatus,
            executionHub = executionHub
        ).also {
            qrcDirectoryWatcher = it
        }
        watcher.start()
    }

    private fun stopQrcWatcher() {
        qrcDirectoryWatcher?.stop()
        qrcDirectoryWatcher = null
        qrcIncrementalPrebuildManager?.stop()
        qrcIncrementalPrebuildManager = null
        QrcMaintenanceCoordinator.finishCurrentIf(
            MaintenanceTaskType.QRC_INCREMENTAL_PREBUILD,
            "service stop watcher",
            ::log
        )
        publishQrcWatcherStatus(
            QrcWatcherStatus(
                watcherRunning = false,
                pendingGroups = 0,
                incrementalRunning = false,
                incrementalSuccess = 0,
                incrementalFailed = 0,
                incrementalSkipped = 0
            )
        )
    }

    private fun refreshCurrentLyric() {
        val handled = gattServerManager?.refreshCurrentPlaybackAndLyric() == true
        if (handled) {
            log("[LyricRetry] manual refresh requested from service")
        } else {
            log("[LyricRetry] manual refresh request not started")
        }
    }

    private fun hasBluetoothRuntimePermissions(): Boolean {
        return BleRuntimePermissions.granted(this)
    }

    private fun bluetoothEnabledOrNull(): Boolean? = try {
        bluetoothAdapter?.isEnabled
    } catch (error: SecurityException) {
        bluetoothAvailable = false
        log("[BLE-RECOVERY] bluetooth state unavailable reason=permission_denied")
        null
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "PlayerAgent Service",
                NotificationManager.IMPORTANCE_LOW
            )
            val notificationManager = getSystemService(NotificationManager::class.java)
            notificationManager.createNotificationChannel(channel)
        }
    }

    private fun createNotification(healthState: BleHealthState): Notification {
        val presentation = PlayerAgentUiStateMapper.notification(healthState)
        val pendingIntentFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        val pendingIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java),
            pendingIntentFlags
        )
        val recoverIntent = PendingIntent.getService(
            this,
            1,
            Intent(this, PlayerAgentForegroundService::class.java).apply {
                action = ACTION_RECOVER_BLE_STACK
            },
            pendingIntentFlags
        )

        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            Notification.Builder(this)
        }

        return builder
            .setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
            .setContentTitle(presentation.title.resolve(this))
            .setContentText(presentation.detail.resolve(this))
            .setContentIntent(pendingIntent)
            .addAction(
                android.R.drawable.ic_popup_sync,
                getString(R.string.notification_check_connection),
                recoverIntent
            )
            .addAction(
                android.R.drawable.ic_menu_view,
                getString(R.string.notification_open_app),
                pendingIntent
            )
            .setOngoing(true)
            .build()
    }

    private fun updateForegroundNotification(healthState: BleHealthState) {
        if (!running || serviceStopping) return
        val presentation = PlayerAgentUiStateMapper.notification(healthState)
        if (presentation == lastNotificationUiState) return
        lastNotificationUiState = presentation
        getSystemService(NotificationManager::class.java)
            .notify(NOTIFICATION_ID, createNotification(healthState))
    }

    private fun log(message: String) {
        val fullMessage = "[PlayerAgent] $message"
        LogBuffer.append(fullMessage)
        publishLog(fullMessage, emitLogcat = false)
    }

    private fun logVerbose(message: String) {
        if (LogConfig.DEBUG_VERBOSE_LOG) {
            log(message)
        }
    }

    private fun logLocalOnly(message: String) {
        publishLog("[PlayerAgent] $message")
    }

    private fun publishLog(fullMessage: String, emitLogcat: Boolean = true) {
        if (emitLogcat) {
            Log.i(TAG, fullMessage)
        }
        var shouldSchedule = false
        synchronized(logBroadcastLock) {
            if (pendingLogBroadcasts.size >= MAX_PENDING_LOG_BROADCASTS) {
                pendingLogBroadcasts.removeFirst()
                droppedLogBroadcastCount += 1
            }
            pendingLogBroadcasts.addLast(fullMessage)
            if (!logBroadcastScheduled) {
                logBroadcastScheduled = true
                shouldSchedule = true
            }
        }
        if (shouldSchedule) {
            mainHandler.postDelayed(flushLogBroadcastRunnable, LOG_BROADCAST_BATCH_MS)
        }
    }

    private fun flushLogBroadcasts() {
        val batch = synchronized(logBroadcastLock) {
            logBroadcastScheduled = false
            if (pendingLogBroadcasts.isEmpty() && droppedLogBroadcastCount == 0) {
                return
            }
            buildList {
                if (droppedLogBroadcastCount > 0) {
                    add("[PlayerAgent] [LogBroadcast] coalesced=$droppedLogBroadcastCount")
                }
                addAll(pendingLogBroadcasts)
            }.also {
                pendingLogBroadcasts.clear()
                droppedLogBroadcastCount = 0
            }
        }
        sendBroadcast(
            Intent(ACTION_LOG)
                .setPackage(packageName)
                .putExtra(EXTRA_LOG_MESSAGE, batch.joinToString("\n"))
        )
    }

    private fun publishQrcWatcherStatus(status: QrcWatcherStatus) {
        sendBroadcast(
            Intent(ACTION_QRC_WATCHER_STATUS)
                .setPackage(packageName)
                .putExtra(EXTRA_QRC_WATCHER_RUNNING, status.watcherRunning)
                .putExtra(EXTRA_QRC_WATCHER_PENDING, status.pendingGroups)
                .putExtra(EXTRA_QRC_INCREMENTAL_RUNNING, status.incrementalRunning)
                .putExtra(EXTRA_QRC_INCREMENTAL_SUCCESS, status.incrementalSuccess)
                .putExtra(EXTRA_QRC_INCREMENTAL_FAILED, status.incrementalFailed)
                .putExtra(EXTRA_QRC_INCREMENTAL_SKIPPED, status.incrementalSkipped)
        )
    }

    private fun publishPlaybackUiState(state: org.json.JSONObject) {
        sendBroadcast(
            Intent(ACTION_PLAYER_UI_STATE)
                .setPackage(packageName)
                .putExtra(EXTRA_UI_TITLE, state.optString("title"))
                .putExtra(EXTRA_UI_ARTIST, state.optString("artist"))
                .putExtra(EXTRA_UI_ALBUM, state.optString("album"))
                .putExtra(EXTRA_UI_LYRIC, state.optString("lyric"))
                .putExtra(EXTRA_UI_LYRIC_STATUS, state.optString("lyricStatus"))
                .putExtra(EXTRA_UI_POSITION, state.optLong("position"))
                .putExtra(EXTRA_UI_DURATION, state.optLong("duration"))
        )
    }

    companion object {
        const val ACTION_LOG = "com.example.playeragent.ACTION_LOG"
        const val ACTION_PLAYER_UI_STATE =
            "com.example.playeragent.ACTION_PLAYER_UI_STATE"
        const val ACTION_QRC_WATCHER_STATUS =
            "com.example.playeragent.ACTION_QRC_WATCHER_STATUS"
        const val ACTION_STOP_SERVICE =
            "com.example.playeragent.ACTION_STOP_SERVICE"
        const val ACTION_START_QRC_WATCHER =
            "com.example.playeragent.ACTION_START_QRC_WATCHER"
        const val ACTION_STOP_QRC_WATCHER =
            "com.example.playeragent.ACTION_STOP_QRC_WATCHER"
        const val ACTION_RECOVER_BLE_STACK =
            "com.example.playeragent.ACTION_RECOVER_BLE_STACK"
        internal const val ACTION_SECONDARY_PACING = "com.example.playeragent.debug.SECONDARY_PACING"
        const val ACTION_DUMP_BLE_DIAGNOSTICS =
            "com.example.playeragent.ACTION_DUMP_BLE_DIAGNOSTICS"
        const val ACTION_REFRESH_CURRENT_LYRIC =
            "com.example.playeragent.ACTION_REFRESH_CURRENT_LYRIC"
        const val EXTRA_LOG_MESSAGE = "extra_log_message"
        private const val LOG_BROADCAST_BATCH_MS = 300L
        private const val MAX_PENDING_LOG_BROADCASTS = 80
        const val EXTRA_QRC_WATCHER_RUNNING = "extra_qrc_watcher_running"
        const val EXTRA_QRC_WATCHER_PENDING = "extra_qrc_watcher_pending"
        const val EXTRA_QRC_INCREMENTAL_RUNNING = "extra_qrc_incremental_running"
        const val EXTRA_QRC_INCREMENTAL_SUCCESS = "extra_qrc_incremental_success"
        const val EXTRA_QRC_INCREMENTAL_FAILED = "extra_qrc_incremental_failed"
        const val EXTRA_QRC_INCREMENTAL_SKIPPED = "extra_qrc_incremental_skipped"
        const val EXTRA_UI_TITLE = "extra_ui_title"
        const val EXTRA_UI_ARTIST = "extra_ui_artist"
        const val EXTRA_UI_ALBUM = "extra_ui_album"
        const val EXTRA_UI_LYRIC = "extra_ui_lyric"
        const val EXTRA_UI_LYRIC_STATUS = "extra_ui_lyric_status"
        const val EXTRA_UI_POSITION = "extra_ui_position"
        const val EXTRA_UI_DURATION = "extra_ui_duration"

        private const val TAG = "PlayerAgent"
        private const val CHANNEL_ID = "player_agent_service"
        private const val NOTIFICATION_ID = 10001
        private const val ADVERTISING_RESTORE_DIAG_DELAY_MS = 1_000L
        private const val BLE_RECOVERY_DELAY_MS = 1_200L
        private const val BLE_HEALTH_WATCHDOG_INTERVAL_MS = 5_000L
        private const val BLE_RECOVERY_COOLDOWN_MS = 30_000L
        private const val SUBSCRIBED_SUSPECT_MS = 30_000L
        private const val SUBSCRIBED_STALE_PROBE_MS = 45_000L
        private const val SUBSCRIBED_PROBE_MIN_INTERVAL_MS = 30_000L
        private const val NOTIFY_FAILURE_RECOVERY_THRESHOLD = 3
        @Volatile
        private var running = false
        @Volatile
        private var latestBleHealthSnapshot = BleHealthSnapshot.stopped()

        fun isRunning(): Boolean = running

        fun bleHealthSnapshot(): BleHealthSnapshot = latestBleHealthSnapshot
    }
}
