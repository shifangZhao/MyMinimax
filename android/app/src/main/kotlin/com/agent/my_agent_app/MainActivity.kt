package com.agent.my_agent_app

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import android.util.Log
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugins.GeneratedPluginRegistrant
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray

class MainActivity : FlutterActivity() {
    private val PERMISSION_CHANNEL = "com.agent.my_agent_app/permissions"
    private val FILE_MANAGER_CHANNEL = "com.pocketagent/file_manager"
    private val SAF_CHANNEL = "com.pocketagent/saf"
    private val CONTACTS_CHANNEL = "com.pocketagent/contacts"
    private val CALENDAR_CHANNEL = "com.pocketagent/calendar"
    private val PHONE_CHANNEL = "com.pocketagent/phone"
    private val LOCATION_CHANNEL = "com.pocketagent/location"
    private val SMS_CHANNEL = "com.pocketagent/sms"
    private val NOTIF_LISTENER_CHANNEL = "com.pocketagent/notification_listener"
    private val DOC_CHANNEL = "com.pocketagent/doc"
    private val OCR_CHANNEL = "com.pocketagent/ocr"
    private val SCREEN_CAPTURE_CHANNEL = "com.pocketagent/screen_capture"
    private val PYTHON_CHANNEL = "com.pocketagent/python"
    private val AMAP_VIEW_TYPE = "com.pocketagent/amap_view"
    private val AMAP_NAVI_VIEW_TYPE = "com.pocketagent/amap_navi_view"
    private val PERMISSION_REQUEST_CODE = 1001

    private var pendingPermission: String? = null
    private var pendingPermissionResult: MethodChannel.Result? = null

    // OCR engine
    private var ocrEngine: OcrEngine? = null

    // Delegated handlers
    private val contactsHandler = ContactsHandler(this)
    private val calendarHandler = CalendarHandler(this)
    private val phoneHandler = PhoneHandler(this)
    private val locationHandler = LocationHandler(this)
    private val smsHandler = SmsHandler(this)
    private val safHandler = SafHandler(this)
    private val screenCaptureHandler = ScreenCaptureHandler(this)
    private val pythonHandler = PythonRuntimeHandler(this)

    override fun onCreate(savedInstanceState: android.os.Bundle?) {
        super.onCreate(savedInstanceState)
        // CPython 改为首次 python_run 时懒启动：预热会常驻 CPython 运行时（含 stdlib/扩展模块），
        // 对启动内存不划算；首次执行多等约 1s，可接受。
        // 如需恢复预热，取消下面注释即可。
        // Thread {
        //     try {
        //         PythonRuntimeHandler.warmUp(applicationContext)
        //     } catch (t: Throwable) {
        //         Log.w("PythonRuntime", "warmUp failed: ${t.message}")
        //     }
        // }.start()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // ── 权限通道 ──
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PERMISSION_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "checkPermission" -> {
                    val permission = call.argument<String>("permission") ?: ""
                    result.success(isPermissionGranted(permission))
                }
                "requestPermission" -> {
                    val permission = call.argument<String>("permission") ?: ""
                    pendingPermission = permission
                    pendingPermissionResult = result
                    requestPermission(permission)
                }
                "openSettings" -> { openAppSettings(); result.success(true) }
                "openNotificationListenerSettings" -> { openNotificationListenerSettings(); result.success(true) }
                "checkSpecialPermission" -> {
                    val permission = call.argument<String>("permission") ?: ""
                    result.success(checkSpecialPermission(permission))
                }
                "isPermissionPermanentlyDenied" -> {
                    val permission = call.argument<String>("permission") ?: ""
                    val neverAskAgain = !ActivityCompat.shouldShowRequestPermissionRationale(this, permission)
                    result.success(neverAskAgain)
                }
                else -> result.notImplemented()
            }
        }

        // ── 文件管理器通道 ──
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, FILE_MANAGER_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "openFolder" -> openFileManager(call.argument<String>("path") ?: "", result)
                else -> result.notImplemented()
            }
        }

        // ── SAF 通道（委托）──
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SAF_CHANNEL).setMethodCallHandler { call, result ->
            safHandler.handle(call, result)
        }

        // ── DOC 通道 ──
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, DOC_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "extractDocText" -> handleExtractDocText(call.argument<String>("path") ?: "", result)
                else -> result.notImplemented()
            }
        }

        // ── OCR 通道 ──
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, OCR_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "loadModel" -> handleOcrLoad(result)
                "recognize" -> handleOcrRecognize(call.argument<String>("imagePath") ?: "", result)
                "dispose" -> handleOcrDispose(result)
                "isLoaded" -> result.success(ocrEngine?.isLoaded ?: false)
                else -> result.notImplemented()
            }
        }

        // ── 委托通道（已有独立 Handler）──
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CONTACTS_CHANNEL).setMethodCallHandler { call, result -> contactsHandler.handle(call, result) }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CALENDAR_CHANNEL).setMethodCallHandler { call, result -> calendarHandler.handle(call, result) }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PHONE_CHANNEL).setMethodCallHandler { call, result -> phoneHandler.handle(call, result) }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, LOCATION_CHANNEL).setMethodCallHandler { call, result -> locationHandler.handle(call, result) }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SMS_CHANNEL).setMethodCallHandler { call, result -> smsHandler.handle(call, result) }

        // ── 通知监听通道 ──
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, NOTIF_LISTENER_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "isPermissionGranted" -> result.success(NotificationListenerService.isEnabled(this))
                "getRecentNotifications" -> {
                    val limit = call.argument<Int>("limit") ?: 50
                    result.success(NotificationListenerService.getNotifications(this, limit))
                }
                "clearNotifications" -> { NotificationListenerService.clearNotifications(this); result.success(true) }
                "postNotification" -> {
                    postNotification(call.argument<String>("title") ?: "", call.argument<String>("body") ?: "")
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }

        // ── 截屏通道 ──
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SCREEN_CAPTURE_CHANNEL).setMethodCallHandler { call, result ->
            screenCaptureHandler.handle(call, result)
        }

        // ── 内嵌 Python（Chaquopy）──
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PYTHON_CHANNEL).setMethodCallHandler { call, result ->
            pythonHandler.handle(call, result)
        }

        // ── 高德地图 PlatformView ──
        // SDK 11.x 隐私合规：必须先声明已展示并同意隐私政策，否则地图不渲染
        try {
            com.amap.api.maps.MapsInitializer.updatePrivacyShow(this, true, true)
            com.amap.api.maps.MapsInitializer.updatePrivacyAgree(this, true)
            com.amap.api.services.core.ServiceSettings.updatePrivacyShow(this, true, true)
            com.amap.api.services.core.ServiceSettings.updatePrivacyAgree(this, true)
        } catch (e: Throwable) {
            android.util.Log.w("MainActivity", "amap privacy init failed: ${e.message}")
        }
        AmapMapView.loadApiKeyFromPrefs(this)
        flutterEngine.platformViewsController.registry.registerViewFactory(
            AMAP_VIEW_TYPE,
            AmapMapViewFactory(flutterEngine.dartExecutor.binaryMessenger)
        )
        flutterEngine.platformViewsController.registry.registerViewFactory(
            AMAP_NAVI_VIEW_TYPE,
            AmapNaviComponentFactory(flutterEngine.dartExecutor.binaryMessenger)
        )

    }

    // ==================== 生命周期 ====================

    override fun onResume() {
        super.onResume()
        smsHandler.processPendingDelete()
    }

    override fun onDestroy() {
        screenCaptureHandler.dispose()
        super.onDestroy()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        safHandler.handleActivityResult(requestCode, resultCode, data)
        screenCaptureHandler.onActivityResult(requestCode, resultCode, data)
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == PERMISSION_REQUEST_CODE) {
            val granted = grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED
            pendingPermissionResult?.success(granted)
            pendingPermissionResult = null
            pendingPermission = null
        }
    }

    // ==================== 权限 ====================

    private fun isPermissionGranted(permission: String): Boolean =
        ContextCompat.checkSelfPermission(this, permission) == PackageManager.PERMISSION_GRANTED

    private fun requestPermission(permission: String) {
        if (isPermissionGranted(permission)) {
            pendingPermissionResult?.success(true)
            pendingPermissionResult = null
            pendingPermission = null
            return
        }
        ActivityCompat.requestPermissions(this, arrayOf(permission), PERMISSION_REQUEST_CODE)
    }

    private fun openAppSettings() {
        startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
            data = Uri.fromParts("package", packageName, null)
        })
    }

    private fun openNotificationListenerSettings() {
        startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS))
    }

    private fun checkSpecialPermission(permission: String): Boolean = when (permission) {
        "notification_listener" -> NotificationListenerService.isEnabled(this)
        else -> false
    }

    // ==================== 文件管理器 ====================

    private fun openFileManager(path: String, result: MethodChannel.Result) {
        try {
            val uri = Uri.parse("file://$path")
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "resource/folder")
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            if (intent.resolveActivity(packageManager) != null) {
                startActivity(intent); result.success(true)
            } else {
                val fallback = Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(uri, "*/*")
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION)
                }
                if (fallback.resolveActivity(packageManager) != null) {
                    startActivity(fallback); result.success(true)
                } else {
                    result.error("NO_APP", "没有可打开文件夹的应用", null)
                }
            }
        } catch (e: Exception) {
            result.error("ERROR", e.message, null)
        }
    }

    // ==================== 通知 ====================

    private fun postNotification(title: String, body: String) {
        try {
            val channelId = "agent_notifications"
            val manager = getSystemService(Context.NOTIFICATION_SERVICE) as android.app.NotificationManager
            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.O) {
                manager.createNotificationChannel(android.app.NotificationChannel(
                    channelId, "PocketAgent", android.app.NotificationManager.IMPORTANCE_DEFAULT
                ))
            }
            val pendingIntent = PendingIntent.getActivity(
                this, 0,
                Intent(this, MainActivity::class.java).apply {
                    flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
                },
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            manager.notify(System.currentTimeMillis().toInt(), android.app.Notification.Builder(this, channelId)
                .setSmallIcon(android.R.drawable.ic_dialog_info)
                .setContentTitle(title.ifEmpty { "PocketAgent" })
                .setContentText(body)
                .setContentIntent(pendingIntent)
                .setAutoCancel(true)
                .setPriority(android.app.Notification.PRIORITY_DEFAULT)
                .build()
            )
        } catch (e: Exception) {
            Log.e("MainActivity", "Failed to post notification", e)
        }
    }

    // ==================== DOC ====================

    private fun handleExtractDocText(path: String, result: MethodChannel.Result) {
        try {
            val file = java.io.File(path)
            if (!file.exists()) { result.error("NOT_FOUND", "DOC 文件不存在: $path", null); return }
            val hwpfDoc = org.apache.poi.hwpf.HWPFDocument(java.io.FileInputStream(file))
            val extractor = org.apache.poi.hwpf.extractor.WordExtractor(hwpfDoc)
            result.success(extractor.text)
            extractor.close(); hwpfDoc.close()
        } catch (e: Exception) {
            Log.e("DOC", "extractDocText failed: $path", e)
            result.error("DOC_ERROR", e.message, null)
        }
    }

    // ==================== OCR ====================

    private fun handleOcrLoad(result: MethodChannel.Result) {
        try {
            Log.i("OCR", "handleOcrLoad called")
            if (ocrEngine == null) ocrEngine = OcrEngine()
            if (ocrEngine!!.isLoaded) {
                Log.i("OCR", "Model already loaded")
                result.success(true); return
            }
            Log.i("OCR", "Loading model...")
            val loaded = ocrEngine!!.load(assets, false)
            Log.i("OCR", "Model load result: $loaded")
            if (loaded) {
                result.success(true)
            } else {
                result.error("OCR_LOAD_ERROR", "模型加载失败", null)
            }
        } catch (e: Exception) {
            Log.e("OCR", "load failed", e)
            result.error("OCR_LOAD_ERROR", e.message, null)
        }
    }

    private fun handleOcrRecognize(imagePath: String, result: MethodChannel.Result) {
        try {
            Log.i("OCR", "Starting recognize: $imagePath")
            if (ocrEngine == null || !ocrEngine!!.isLoaded) {
                Log.e("OCR", "Engine not loaded")
                result.error("OCR_NOT_READY", "OCR 模型未加载", null)
                return
            }
            val text = ocrEngine!!.recognize(imagePath)
            Log.i("OCR", "Recognize done: ${text.take(50)}")
            result.success(text)
        } catch (e: Exception) {
            Log.e("OCR", "recognize failed: $imagePath", e)
            result.error("OCR_ERROR", e.message, null)
        }
    }

    private fun handleOcrDispose(result: MethodChannel.Result) {
        try { ocrEngine?.dispose(); ocrEngine = null; result.success(true) }
        catch (e: Exception) { result.error("OCR_ERROR", e.message, null) }
    }

    // ==================== 后台引擎 ====================

    companion object EngineHolder {
        private var backgroundEngine: FlutterEngine? = null

        fun createBackgroundEngine(context: Context): FlutterEngine {
            backgroundEngine?.let { return it }
            val engine = FlutterEngine(context.applicationContext)
            GeneratedPluginRegistrant.registerWith(engine)
            engine.dartExecutor.executeDartEntrypoint(
                io.flutter.embedding.engine.dart.DartExecutor.DartEntrypoint(
                    "package:pocketagent/main.dart",
                    "backgroundAgentEntrypoint"
                )
            )
            backgroundEngine = engine
            return engine
        }

        fun releaseBackgroundEngine() {
            backgroundEngine?.destroy()
            backgroundEngine = null
        }
    }
}
