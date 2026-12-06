package com.agent.my_agent_app

import android.content.Context
import android.hardware.GeomagneticField
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.RectF
import android.util.Log
import android.view.View
import com.amap.api.location.AMapLocation
import com.amap.api.location.AMapLocationClient
import com.amap.api.location.AMapLocationClientOption
import com.amap.api.location.AMapLocationListener
import com.amap.api.maps.AMap
import com.amap.api.maps.CameraUpdateFactory
import com.amap.api.maps.MapsInitializer
import com.amap.api.maps.TextureMapView
import com.amap.api.maps.AMapUtils
import com.amap.api.maps.model.Arc
import com.amap.api.maps.model.ArcOptions
import com.amap.api.maps.model.BitmapDescriptor
import com.amap.api.maps.model.BitmapDescriptorFactory
import com.amap.api.maps.model.CameraPosition
import com.amap.api.maps.model.Circle
import com.amap.api.maps.model.CircleOptions
import com.amap.api.maps.model.GroundOverlay
import com.amap.api.maps.model.GroundOverlayOptions
import com.amap.api.maps.model.LatLng
import com.amap.api.maps.model.LatLngBounds
import com.amap.api.maps.model.Marker
import com.amap.api.maps.model.MarkerOptions
import com.amap.api.maps.model.MyLocationStyle
import com.amap.api.maps.model.Polygon
import com.amap.api.maps.model.PolygonOptions
import com.amap.api.maps.model.Polyline
import com.amap.api.maps.model.PolylineOptions
import com.amap.api.maps.model.Text
import com.amap.api.maps.model.TextOptions
import com.amap.api.maps.model.VisibleRegion
import com.amap.api.navi.model.NaviLatLng
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.platform.PlatformView
import java.io.File
import java.io.FileOutputStream
import kotlin.math.roundToInt

/**
 * 全新地图 PlatformView（AMap 3D SDK 11.3 标准版）。
 *
 * 职责：地图渲染、覆盖物（marker/路线/面/圆/弧/文字/贴图）、事件回传、
 * 定位（独立 AMapLocationClient）、截图/缓存管理、个性化样式。
 *
 * 与 Dart 的消息协议见 map_page.dart（62 个下发方法 + 事件回调）。
 */
class AmapMapView(
    private val context: Context,
    private val channel: MethodChannel,
    apiKey: String?,
) : PlatformView, MethodChannel.MethodCallHandler {

    // 注意：TextureMapView 必须在 applyApiKey 之后创建，
    // 所以这里声明为延迟赋值，构造放在 init 里（Kotlin 属性初始化先于 init 块执行）。
    private val mapView: TextureMapView
    private val map: AMap

    // ── overlay 管理 ──
    private val markers = mutableListOf<Marker>()
    /** 路线上的方向箭头，单独存一份，清路线时可以一起清掉 */
    private val arrowMarkers = mutableListOf<Marker>()
    private val polylines = mutableListOf<Polyline>()
    private val polygons = mutableListOf<Polygon>()
    private val circles = mutableListOf<Circle>()
    private val arcs = mutableListOf<Arc>()
    private val texts = mutableListOf<Text>()
    private val grounds = mutableListOf<GroundOverlay>()
    private var markerDraggable = false
    private var userMarker: Marker? = null
    /** 用户标记当前朝向（度，真北为 0，顺时针） */
    private var markerHeading = 0f
    /** 上一次写 marker 时地图的旋转角，用来跳过无意义的重复写入 */
    private var lastAppliedBearing = 0f
    /** 手机朝向（已修正磁偏角），-1 表示暂不可用 */
    private var sensorAzimuth = -1f
    /** GPS 行进方向，-1 表示不可用 */
    private var gpsBearing = -1f
    /** 最近一次定位速度（m/s），用于融合权重 */
    private var lastSpeed = 0f
    /** 磁偏角（度，东偏为正），按位置/时间刷新 */
    private var declination = 0f
    private var lastDeclinationAt = 0L
    private var lastDeclinationLoc: LatLng? = null
    /** 手机朝向传感器可用时以它为主，不可用才退回 GPS/路线切线 */
    private var hasHeadingSensor = false
    /** 导航「车头朝上」跟随：地图按朝向旋转，车标固定朝上 */
    private var naviFollow = false
    private var sensorManager: SensorManager? = null
    private val headingSensorListener = object : SensorEventListener {
        private val rot = FloatArray(9)

        override fun onSensorChanged(event: SensorEvent) {
            if (destroyed) return
            if (event.sensor.type != Sensor.TYPE_ROTATION_VECTOR) return
            try {
                SensorManager.getRotationMatrixFromVector(rot, event.values)
            } catch (e: Throwable) {
                return
            }
            // rot 把设备坐标映射到世界坐标（X 东、Y 北、Z 天）。
            // 竖握导航时「后摄方向」（设备 -Z）就是用户朝向；手机平放时 -Z 垂直向下、
            // 水平分量为 0，这时退回「屏幕上方」（设备 +Y）。按后摄方向的水平分量加权两者，
            // 否则竖握时直接取 +Y 会让方位角退化，箭头乱指。
            val backX = -rot[2]
            val backY = -rot[5]
            val topX = rot[1]
            val topY = rot[4]
            val backHoriz = Math.hypot(backX.toDouble(), backY.toDouble()).toFloat()
            val w = (backHoriz / 0.45f).coerceIn(0f, 1f)
            val x = w * backX + (1f - w) * topX
            val y = w * backY + (1f - w) * topY
            if (Math.hypot(x.toDouble(), y.toDouble()) < 0.1) return
            var deg = Math.toDegrees(Math.atan2(x.toDouble(), y.toDouble())).toFloat()
            // 传感器给的是磁北方位，加上磁偏角换算成真北
            deg = (deg + declination + 360f) % 360f
            sensorAzimuth = deg
        }

        override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {}
    }
    /**
     * 朝向主循环（约 16Hz）：融合传感器/路线切线 → 低通平滑 → 写 marker.rotateAngle。
     * 统一一个节拍做，避免两路数据各自写角度互相打架。
     */
    private val headingTicker = object : Runnable {
        private var frame = 0
        override fun run() {
            if (destroyed) return
            val target = fusedHeading()
            if (target >= 0f && userMarker != null) {
                val delta = ((target - markerHeading + 540f) % 360f) - 180f
                if (Math.abs(delta) > 0.4f) {
                    // 0.35 的系数：约 60ms 收敛，跟手又不抖
                    markerHeading = (markerHeading + delta * 0.35f + 360f) % 360f
                    applyMarkerRotation()
                }
            }
            // 「车头朝上」跟随：地图整体按朝向转，车标保持屏幕朝上；约 5Hz 刷新相机即可
            frame++
            if (naviFollow && NaviEngine.isNavigating && frame % 3 == 0) updateFollowBearing()
            uiHandler.postDelayed(this, 60)
        }
    }

    // ── 状态 ──
    private var language = "zh"
    private var darkMode = false
    private var satelliteMode = false
    private var trafficMode = false
    private var userInteracting = false
    private var destroyed = false
    private var lastEmit = 0L
    private var customStylePath: String? = null

    // ── 定位 ──
    private var locationClient: AMapLocationClient? = null
    private val locationListener = AMapLocationListener { loc -> onLocationChanged(loc) }
    // 用户位置图标（由 Dart 生成的位图）、锚点、以及「下次定位回调要把地图移过去」标记
    private var userIconDesc: BitmapDescriptor? = null
    private var userIconAnchorX = 0.5f
    private var userIconAnchorY = 0.85f
    private var pendingLocateCenter = false
    private var lastLoc: LatLng? = null
    /** 最近一次定位的文本摘要，供「定位SDK信息」展示 */
    private var lastDetailText = ""
    private val uiHandler = android.os.Handler(android.os.Looper.getMainLooper())

    init {
        applyApiKey(apiKey)
        NaviEngine.ensureInit(context)
        NaviEngine.addChannel(channel)
        mapView = TextureMapView(context)
        map = mapView.map
        configureMap()
        mapView.onCreate(null)
        map.setOnMapClickListener { latlng ->
            channel.invokeMethod("onMapClick", mapOf("lat" to latlng.latitude, "lng" to latlng.longitude))
        }
        map.setOnMapLongClickListener { latlng ->
            channel.invokeMethod("onMapLongClick", mapOf("lat" to latlng.latitude, "lng" to latlng.longitude))
        }
        map.setOnPOIClickListener { poi ->
            channel.invokeMethod(
                "onPOIClick",
                mapOf(
                    "name" to (poi.name ?: ""),
                    "poiId" to (poi.poiId ?: ""),
                    "lat" to poi.coordinate.latitude,
                    "lng" to poi.coordinate.longitude,
                )
            )
        }
        map.setOnMarkerClickListener { marker ->
            channel.invokeMethod(
                "onMarkerClick",
                mapOf(
                    "title" to (marker.title ?: ""),
                    "snippet" to (marker.snippet ?: ""),
                    "lat" to marker.position.latitude,
                    "lng" to marker.position.longitude,
                ),
            )
            // 返回 true 吃掉这次事件，否则地图会同时触发 onMapClick → 逆地理卡盖住图钉卡
            true
        }
        map.setOnMarkerDragListener(object : AMap.OnMarkerDragListener {
            override fun onMarkerDragStart(marker: Marker) =
                emitDrag("onMarkerDragStart", marker)

            override fun onMarkerDrag(marker: Marker) = emitDrag("onMarkerDrag", marker)

            override fun onMarkerDragEnd(marker: Marker) = emitDrag("onMarkerDragEnd", marker)
        })
        map.setOnCameraChangeListener(object : AMap.OnCameraChangeListener {
            override fun onCameraChange(position: CameraPosition?) {
                // 只在旋转角真的变了才重写车标角度，缩放/平移时不碰 marker 层，避免地图跟着"重绘"
                if (position != null && !destroyed &&
                    Math.abs(position.bearing - lastAppliedBearing) > 0.3f
                ) {
                    lastAppliedBearing = position.bearing
                    applyMarkerRotation()
                }
                // SurfaceTexture 型视图不会自己 invalidate（官方 platform view 文档要求手动调用），
                // 否则 Flutter 侧可能拿到上一帧纹理，表现为手势中整帧白闪
                if (!destroyed) mapView.invalidate()
            }

            override fun onCameraChangeFinish(position: CameraPosition?) {
                if (position == null || destroyed) return
                val now = System.currentTimeMillis()
                if (now - lastEmit < 200) return
                lastEmit = now
                val region: VisibleRegion? = map.projection?.visibleRegion
                channel.invokeMethod(
                    "onCameraChange",
                    mapOf(
                        "lat" to position.target.latitude,
                        "lng" to position.target.longitude,
                        "zoom" to position.zoom,
                        "tilt" to position.tilt,
                        "bearing" to position.bearing,
                        "swLat" to (region?.latLngBounds?.southwest?.latitude ?: 0.0),
                        "swLng" to (region?.latLngBounds?.southwest?.longitude ?: 0.0),
                        "neLat" to (region?.latLngBounds?.northeast?.latitude ?: 0.0),
                        "neLng" to (region?.latLngBounds?.northeast?.longitude ?: 0.0),
                        "userInteracting" to userInteracting,
                    ),
                )
            }
        })
        map.setOnMapLoadedListener {
            channel.invokeMethod("onMapLoaded", emptyMap<Any?, Any?>())
        }
        channel.setMethodCallHandler(this)
    }

    private fun applyApiKey(apiKey: String?) {
        val key = if (!apiKey.isNullOrBlank()) apiKey else _storedApiKey
        if (!key.isNullOrBlank()) {
            MapsInitializer.setApiKey(key)
            NaviEngine.setApiKey(context, key)
        } else {
            loadApiKeyFromPrefs(context)
        }
    }

    private fun configureMap() {
        // 高德默认渲染帧率偏低，拖动时明显掉帧；拉到 60fps
        try {
            map.setRenderFps(60)
        } catch (e: Throwable) {
            Log.w("AmapMapView", "setRenderFps failed: ${e.message}")
        }
        // 原生缩放按钮会与 Flutter 浮层抢视觉，关掉走手势
        map.uiSettings.isZoomControlsEnabled = false
        map.uiSettings.isScaleControlsEnabled = true
        // 原生指北针在左下但会被顶部搜索框压住，关掉，改由 Flutter 侧画一个
        map.uiSettings.isCompassEnabled = false
        map.uiSettings.isMyLocationButtonEnabled = false
        map.uiSettings.isRotateGesturesEnabled = true
        map.showBuildings(true)
        map.showIndoorMap(true)
        map.isTrafficEnabled = false
        map.maxZoomLevel = 19f
        map.minZoomLevel = 3f
        map.moveCamera(CameraUpdateFactory.zoomTo(12f))
        uiHandler.post(headingTicker)
        // 手机朝向：有 rotation vector 就一路跟着手机转（16Hz 更新 + 低通平滑）
        try {
            sensorManager = context.getSystemService(Context.SENSOR_SERVICE) as? SensorManager
            val sensor = sensorManager?.getDefaultSensor(Sensor.TYPE_ROTATION_VECTOR)
            if (sensor != null && sensorManager != null) {
                hasHeadingSensor = sensorManager?.registerListener(
                    headingSensorListener,
                    sensor,
                    SensorManager.SENSOR_DELAY_UI,
                ) == true
            }
        } catch (e: Throwable) {
            Log.w("AmapMapView", "register heading sensor failed: ${e.message}")
        }
    }

    // ── 定位 ──

    private fun ensureLocationClient() {
        if (locationClient != null) return
        val client = AMapLocationClient(context)
        val option = AMapLocationClientOption()
        option.locationMode = AMapLocationClientOption.AMapLocationMode.Hight_Accuracy
        option.interval = 1000
        option.setNeedAddress(true)
        option.setOnceLocationLatest(false)
        option.setGpsFirst(true)
        // 开启传感器：低速/静止时也能拿到较准的方向角，车标转向才跟得上
        try {
            option.isSensorEnable = true
        } catch (e: Throwable) {
            Log.w("AmapMapView", "setSensorEnable failed: ${e.message}")
        }
        client.setLocationOption(option)
        client.setLocationListener(locationListener)
        client.startLocation()
        locationClient = client
    }

    private fun onLocationChanged(loc: AMapLocation?) {
        if (loc == null || destroyed) return
        if (loc.errorCode != 0) {
            channel.invokeMethod(
                "onLocationDetail",
                mapOf("errorCode" to loc.errorCode, "errorInfo" to (loc.errorInfo ?: "")),
            )
            return
        }
        channel.invokeMethod(
            "onLocationDetail",
            mapOf(
                "lat" to loc.latitude,
                "lng" to loc.longitude,
                "altitude" to loc.altitude,
                "accuracy" to loc.accuracy,
                "speed" to loc.speed,
                "bearing" to loc.bearing,
                "address" to (loc.address ?: ""),
                "province" to (loc.province ?: ""),
                "city" to (loc.city ?: ""),
                "district" to (loc.district ?: ""),
                "street" to (loc.street ?: ""),
                "cityCode" to (loc.cityCode ?: ""),
                "adCode" to (loc.adCode ?: ""),
                "satellites" to loc.satellites,
                "locationType" to loc.locationType,
                "coordType" to (loc.coordType ?: ""),
                "gpsAccuracyStatus" to loc.gpsAccuracyStatus,
                "errorCode" to 0,
            ),
        )
        // 地图侧：更新用户位置标记；首次定位或点「定位」时把相机移过去
        val latLng = LatLng(loc.latitude, loc.longitude)
        lastDetailText = buildString {
            append("%.6f, %.6f".format(loc.latitude, loc.longitude))
            append("  ·  精度 ${loc.accuracy.toInt()}m")
            if (loc.satellites > 0) append("  ·  卫星 ${loc.satellites}")
            if (!loc.address.isNullOrEmpty()) append("\n${loc.address}")
        }
        uiHandler.post {
            if (destroyed) return@post
            lastLoc = latLng
            upsertUserMarker(latLng)
            updateDeclination(latLng, loc.altitude)
            updateUserHeading(loc.bearing, loc.speed)
            if (pendingLocateCenter) {
                centerOn(latLng)
                pendingLocateCenter = false
            }
        }
    }

    /** 创建/移动用户位置标记（图标未就绪时先用默认标记兜底） */
    private fun upsertUserMarker(latLng: LatLng) {
        if (destroyed) return
        val existing = userMarker
        if (existing == null) {
            val opts = MarkerOptions()
                .position(latLng)
                .anchor(userIconAnchorX, userIconAnchorY)
                .rotateAngle(rotateAngleOf((markerHeading - currentMapBearing() + 720f) % 360f))
                .zIndex(20f)
            val desc = userIconDesc
            if (desc != null) {
                opts.icon(desc)
            } else {
                opts.icon(BitmapDescriptorFactory.defaultMarker(BitmapDescriptorFactory.HUE_AZURE))
            }
            userMarker = map.addMarker(opts)
        } else {
            existing.position = latLng
        }
    }

    /**
     * 方位角（真北 0、顺时针）→ Marker.rotateAngle。
     * 真机上 Marker 的 positive 角度是逆时针转的，所以这里要取反，否则手一转向箭头就反着跑。
     */
    private fun rotateAngleOf(heading: Float): Float = (360f - heading) % 360f

    /** 地图当前旋转角（顺时针为正，正北 0） */
    private fun currentMapBearing(): Float = try {
        map.cameraPosition.bearing
    } catch (e: Throwable) {
        0f
    }

    /**
     * 把「地理朝向」落到屏幕上：屏幕角 = 朝向 - 地图旋转角。
     * 这样北向上时箭头随手机转；地图被手动转过去时箭头反向补偿，仍然指着同一个地理方向。
     */
    private fun applyMarkerRotation() {
        val marker = userMarker ?: return
        val screen = (markerHeading - currentMapBearing() + 720f) % 360f
        marker.rotateAngle = rotateAngleOf(screen)
    }

    /** 跟随模式：把地图转到「车头/手机朝向朝上」，车标因此固定在屏幕上方 */
    private fun updateFollowBearing() {
        try {
            val target = markerHeading
            val cur = currentMapBearing()
            val delta = ((target - cur + 540f) % 360f) - 180f
            if (Math.abs(delta) < 3f) return
            map.animateCamera(
                CameraUpdateFactory.changeBearing((cur + delta + 360f) % 360f),
                260,
                null,
            )
        } catch (e: Throwable) {
            Log.w("AmapMapView", "updateFollowBearing failed: ${e.message}")
        }
    }

    /**
     * 融合朝向（高德同款思路）：
     * - 有手机朝向传感器 → 用它（已加磁偏角），静止也准；
     * - 导航中再按速度与「路线切线方向」加权：慢速全信传感器，快起来逐渐信路线，
     *   骑车/开车不会因为磁干扰让箭头乱摆，也不会因为 GPS 慢而滞后。
     * 返回 -1 表示暂时没有可信方向。
     */
    private fun fusedHeading(): Float {
        val route: Float = if (NaviEngine.isNavigating) {
            lastLoc?.let { NaviEngine.bearingAt(it.latitude, it.longitude) } ?: -1f
        } else {
            -1f
        }
        val sensor = sensorAzimuth
        if (!hasHeadingSensor || sensor < 0f) {
            // 没有传感器：导航用路线切线，浏览用 GPS 行进方向
            if (route >= 0f) return route
            if (gpsBearing >= 0f && lastSpeed >= 0.6f) return gpsBearing
            return -1f
        }
        if (route < 0f) return sensor
        val w = when {
            lastSpeed <= 1.5f -> 1f
            lastSpeed >= 5f -> 0.25f
            else -> 1f - (lastSpeed - 1.5f) / 3.5f * 0.75f
        }
        // 用单位向量加权，避免 359°/1° 跨界跳变
        val sa = Math.toRadians(sensor.toDouble())
        val ra = Math.toRadians(route.toDouble())
        val x = w * Math.sin(sa) + (1 - w) * Math.sin(ra)
        val y = w * Math.cos(sa) + (1 - w) * Math.cos(ra)
        var deg = Math.toDegrees(Math.atan2(x, y)).toFloat()
        if (deg < 0f) deg += 360f
        return deg
    }

    /** 磁偏角：位置移动超过 2km 或 10 分钟才重算（这个值变得很慢） */
    private fun updateDeclination(latLng: LatLng, altitude: Double) {
        val now = System.currentTimeMillis()
        val moved = lastDeclinationLoc?.let {
            AMapUtils.calculateLineDistance(it, latLng) > 2000.0
        } ?: true
        if (!moved && now - lastDeclinationAt < 10 * 60 * 1000L) return
        try {
            declination = GeomagneticField(
                latLng.latitude.toFloat(),
                latLng.longitude.toFloat(),
                altitude.toFloat(),
                now,
            ).declination
            lastDeclinationAt = now
            lastDeclinationLoc = latLng
        } catch (e: Throwable) {
            Log.w("AmapMapView", "declination failed: ${e.message}")
        }
    }

    /** 记录定位给的速度与行进方向（真正的融合在 headingTicker 里做） */
    private fun updateUserHeading(bearing: Float, speed: Float) {
        lastSpeed = if (speed.isNaN()) 0f else speed
        if (!bearing.isNaN() && bearing > 0f && bearing < 360f) gpsBearing = bearing
    }

    /** 把地图中心平移到指定位置（保持当前缩放级别） */
    private fun centerOn(latLng: LatLng) {
        try {
            val zoom = map.cameraPosition.zoom.coerceAtLeast(15f)
            map.animateCamera(CameraUpdateFactory.newLatLngZoom(latLng, zoom))
        } catch (e: Throwable) {
            android.util.Log.w("AmapMapView", "centerOn failed: ${e.message}")
        }
    }

    // ── MethodChannel 分发 ──

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (destroyed) {
            result.success(null)
            return
        }
        val args = call.arguments as? Map<*, *> ?: emptyMap<Any?, Any?>()
        try {
            when (call.method) {
                "setApiKey" -> {
                    applyApiKey(args["key"] as? String)
                    result.success(null)
                }
                "refreshMap" -> invalidateTiles(result)
                "resumeMap" -> { mapView.onResume(); result.success(null) }
                "pauseMap" -> { mapView.onPause(); result.success(null) }
                "setLanguage" -> {
                    language = args["language"] as? String ?: "zh"
                    map.setMapLanguage(if (language == "en") AMap.ENGLISH else AMap.CHINESE)
                    result.success(null)
                }
                "setLogoPosition" -> {
                    map.uiSettings.logoPosition = (args["position"] as? Int) ?: 0
                    result.success(null)
                }
                "set3D" -> {
                    val enabled = args["enabled"] as? Boolean ?: false
                    if (enabled) {
                        map.moveCamera(CameraUpdateFactory.changeTilt(55f))
                        map.moveCamera(CameraUpdateFactory.zoomTo(17f))
                    } else {
                        map.moveCamera(CameraUpdateFactory.changeTilt(0f))
                    }
                    result.success(null)
                }
                "setDark" -> {
                    darkMode = args["enabled"] as? Boolean ?: false
                    applyMapType()
                    result.success(null)
                }
                // ── 个性化地图样式（由 Dart 下发 JSON，落盘后交给 SDK） ──
                "setCustomMapStyle" -> {
                    val json = args["json"] as? String
                    if (json.isNullOrBlank()) {
                        result.success(false)
                    } else {
                        try {
                            val dir = File(context.cacheDir, "map_style")
                            dir.mkdirs()
                            val f = File(dir, "custom_style.data")
                            f.writeText(json)
                            customStylePath = f.absolutePath
                            map.setCustomMapStylePath(f.absolutePath)
                            map.setMapCustomEnable(!darkMode && !satelliteMode)
                            result.success(true)
                        } catch (e: Throwable) {
                            Log.w("AmapMapView", "setCustomMapStyle failed: ${e.message}")
                            result.success(false)
                        }
                    }
                }
                "clearCustomMapStyle" -> {
                    customStylePath = null
                    map.setMapCustomEnable(false)
                    result.success(null)
                }
                "setTraffic" -> {
                    trafficMode = args["enabled"] as? Boolean ?: false
                    map.isTrafficEnabled = trafficMode
                    result.success(null)
                }
                "setSatellite" -> {
                    satelliteMode = args["enabled"] as? Boolean ?: false
                    applyMapType()
                    result.success(null)
                }
                "locate" -> {
                    pendingLocateCenter = true
                    ensureLocationClient()
                    // 已有缓存定位时立即归位，不必等下一次回调
                    val cached = lastLoc
                    if (cached != null) {
                        centerOn(cached)
                        pendingLocateCenter = false
                    }
                    result.success(null)
                }
                "moveCamera" -> {
                    val lat = (args["lat"] as? Number)?.toDouble() ?: return result.success(null)
                    val lng = (args["lng"] as? Number)?.toDouble() ?: return result.success(null)
                    val zoom = (args["zoom"] as? Number)?.toDouble()
                    val animate = args["animate"] as? Boolean ?: true
                    val update = if (zoom != null) {
                        CameraUpdateFactory.newLatLngZoom(LatLng(lat, lng), zoom.toFloat())
                    } else {
                        CameraUpdateFactory.changeLatLng(LatLng(lat, lng))
                    }
                    if (animate) map.animateCamera(update) else map.moveCamera(update)
                    result.success(null)
                }
                "fitBounds" -> {
                    val b = LatLngBounds.Builder()
                    b.include(LatLng((args["lat1"] as? Number)?.toDouble() ?: 0.0, (args["lng1"] as? Number)?.toDouble() ?: 0.0))
                    b.include(LatLng((args["lat2"] as? Number)?.toDouble() ?: 0.0, (args["lng2"] as? Number)?.toDouble() ?: 0.0))
                    val padding = (args["padding"] as? Number)?.toInt() ?: 80
                    map.animateCamera(CameraUpdateFactory.newLatLngBoundsRect(b.build(), padding, padding, padding, padding))
                    result.success(null)
                }
                "getZoomLevel" -> result.success(map.cameraPosition.zoom)
                "showMapText" -> result.success(null)
                "addMarkers" -> { addMarkers(args); result.success(null) }
                // 注意：userMarker 不在 markers 列表里，这里不能把它置空，
                // 否则旧标记留在图上、引用丢了，下次定位又会 addMarker → 越点越多
                "clearMarkers" -> { markers.forEach { it.remove() }; markers.clear(); result.success(null) }
                "drawRoute" -> {
                    val pts = toLatLngs(args["points"])
                    val color = (args["color"] as? Number)?.toInt() ?: Color.parseColor("#2196F3")
                    val width = (args["width"] as? Number)?.toFloat() ?: 16f
                    // 描边（casing）：先画一条更宽的白线垫底，路线才有「马路」的厚度
                    val casingColor = (args["casingColor"] as? Number)?.toInt()
                    val casingWidth = (args["casingWidth"] as? Number)?.toFloat() ?: (width + 10f)
                    if (pts.size >= 2 && casingColor != null) {
                        polylines.add(
                            map.addPolyline(
                                PolylineOptions().addAll(pts)
                                    .width(casingWidth)
                                    .color(casingColor)
                                    .zIndex(9f)
                            )
                        )
                    }
                    if (pts.isNotEmpty()) {
                        polylines.add(
                            map.addPolyline(
                                PolylineOptions().addAll(pts)
                                    .width(width)
                                    .color(color)
                                    .zIndex(10f)
                            )
                        )
                    }
                    result.success(null)
                }
                "clearRoutes" -> {
                    polylines.forEach { it.remove() }
                    polylines.clear()
                    arrowMarkers.forEach { it.remove() }
                    arrowMarkers.clear()
                    result.success(null)
                }
                "drawPolygon" -> {
                    val pts = toLatLngs(args["points"])
                    if (pts.isNotEmpty()) {
                        polygons.add(
                            map.addPolygon(
                                PolygonOptions()
                                    .addAll(pts)
                                    .strokeColor((args["strokeColor"] as? Number)?.toInt() ?: Color.BLUE)
                                    .fillColor((args["fillColor"] as? Number)?.toInt() ?: 0x33000000)
                                    .strokeWidth((args["strokeWidth"] as? Number)?.toFloat() ?: 6f)
                            )
                        )
                    }
                    result.success(null)
                }
                "clearPolygons" -> { polygons.forEach { it.remove() }; polygons.clear(); result.success(null) }
                "drawCircle" -> {
                    val lat = (args["lat"] as? Number)?.toDouble() ?: 0.0
                    val lng = (args["lng"] as? Number)?.toDouble() ?: 0.0
                    val radius = (args["radius"] as? Number)?.toDouble() ?: 100.0
                    circles.add(
                        map.addCircle(
                            CircleOptions()
                                .center(LatLng(lat, lng))
                                .radius(radius)
                                .strokeColor((args["strokeColor"] as? Number)?.toInt() ?: Color.BLUE)
                                .fillColor((args["fillColor"] as? Number)?.toInt() ?: 0x22000000)
                                .strokeWidth((args["strokeWidth"] as? Number)?.toFloat() ?: 6f)
                        )
                    )
                    result.success(null)
                }
                "clearCircles" -> { circles.forEach { it.remove() }; circles.clear(); result.success(null) }
                "drawArc" -> {
                    val s = LatLng((args["startLat"] as? Number)?.toDouble() ?: 0.0, (args["startLng"] as? Number)?.toDouble() ?: 0.0)
                    val m = LatLng((args["midLat"] as? Number)?.toDouble() ?: 0.0, (args["midLng"] as? Number)?.toDouble() ?: 0.0)
                    val e = LatLng((args["endLat"] as? Number)?.toDouble() ?: 0.0, (args["endLng"] as? Number)?.toDouble() ?: 0.0)
                    arcs.add(
                        map.addArc(
                            ArcOptions().point(s, m, e)
                                .strokeColor((args["color"] as? Number)?.toInt() ?: Color.RED)
                                .strokeWidth((args["width"] as? Number)?.toFloat() ?: 8f)
                        )
                    )
                    result.success(null)
                }
                "clearArcs" -> { arcs.forEach { it.remove() }; arcs.clear(); result.success(null) }
                "drawText" -> {
                    val lat = (args["lat"] as? Number)?.toDouble() ?: 0.0
                    val lng = (args["lng"] as? Number)?.toDouble() ?: 0.0
                    val text = args["text"] as? String ?: ""
                    if (text.isNotEmpty()) {
                        texts.add(
                            map.addText(
                                TextOptions()
                                    .position(LatLng(lat, lng))
                                    .text(text)
                                    .fontColor((args["fontColor"] as? Number)?.toInt() ?: Color.BLACK)
                                    .fontSize((args["fontSize"] as? Number)?.toInt() ?: 14)
                                    .backgroundColor((args["bgColor"] as? Number)?.toInt() ?: 0x00FFFFFF)
                            )
                        )
                    }
                    result.success(null)
                }
                "clearTexts" -> { texts.forEach { it.remove() }; texts.clear(); result.success(null) }
                "addGroundOverlay" -> {
                    val path = args["path"] as? String ?: return result.success(null)
                    val bitmap = decodeImage(path)
                    if (bitmap != null) {
                        grounds.add(
                            map.addGroundOverlay(
                                GroundOverlayOptions()
                                    .image(BitmapDescriptorFactory.fromBitmap(bitmap))
                                    .positionFromBounds(
                                        LatLngBounds(
                                            LatLng((args["swLat"] as? Number)?.toDouble() ?: 0.0, (args["swLng"] as? Number)?.toDouble() ?: 0.0),
                                            LatLng((args["neLat"] as? Number)?.toDouble() ?: 0.0, (args["neLng"] as? Number)?.toDouble() ?: 0.0),
                                        )
                                    )
                                    .transparency(0.2f)
                            )
                        )
                    }
                    result.success(null)
                }
                "clearGroundOverlays" -> { grounds.forEach { it.remove() }; grounds.clear(); result.success(null) }
                "setMarkerDraggable" -> {
                    markerDraggable = args["enabled"] as? Boolean ?: false
                    markers.forEach { it.isDraggable = markerDraggable }
                    result.success(null)
                }
                "addArrowMarkers" -> {
                    val positions = args["positions"] as? List<*> ?: emptyList<Any?>()
                    val color = (args["color"] as? Number)?.toInt() ?: Color.BLUE
                    for (p in positions) {
                        val arr = p as? List<*> ?: continue
                        if (arr.size < 3) continue
                        val lat = (arr[0] as? Number)?.toDouble() ?: continue
                        val lng = (arr[1] as? Number)?.toDouble() ?: continue
                        val heading = (arr[2] as? Number)?.toFloat() ?: 0f
                        val bitmap = arrowBitmap(color)
                        arrowMarkers.add(
                            map.addMarker(
                                MarkerOptions()
                                    .position(LatLng(lat, lng))
                                    .icon(BitmapDescriptorFactory.fromBitmap(bitmap))
                                    .anchor(0.5f, 0.5f)
                                    .rotateAngle(heading - 90f)
                                    .setFlat(true)
                            )
                        )
                    }
                    result.success(null)
                }
                "updateUserMarkerIcon" -> {
                    val data = args["data"] as? ByteArray
                    val anchorX = (args["anchorX"] as? Number)?.toFloat() ?: 0.5f
                    val anchorY = (args["anchorY"] as? Number)?.toFloat() ?: 0.9f
                    if (data != null) {
                        val bitmap = BitmapFactory.decodeByteArray(data, 0, data.size)
                        userIconDesc = BitmapDescriptorFactory.fromBitmap(bitmap)
                        userIconAnchorX = anchorX
                        userIconAnchorY = anchorY
                        userMarker?.let {
                            it.setIcon(userIconDesc)
                            it.setAnchor(anchorX, anchorY)
                        }
                        // 图标送达前可能已经有定位点了，这里补建标记
                        val loc = lastLoc
                        if (userMarker == null && loc != null) {
                            uiHandler.post { upsertUserMarker(loc) }
                        }
                    }
                    result.success(null)
                }
                "animateMarker" -> {
                    val idx = (args["markerIndex"] as? Number)?.toInt() ?: -1
                    val path = toLatLngs(args["path"])
                    val durationMs = (args["durationMs"] as? Number)?.toLong() ?: 2000L
                    if (idx in markers.indices && path.isNotEmpty()) {
                        animateMarker(markers[idx], path, durationMs)
                    }
                    result.success(null)
                }
                "measureDistance" -> {
                    val pts = toLatLngs(args["points"])
                    var total = 0.0
                    for (i in 1 until pts.size) {
                        total += AMapUtils.calculateLineDistance(pts[i - 1], pts[i])
                    }
                    result.success(total.roundToInt())
                }
                "getScreenshot" -> {
                    map.getMapScreenShot(object : AMap.OnMapScreenShotListener {
                        override fun onMapScreenShot(bitmap: Bitmap?) {
                            result.success(bitmap?.let { saveScreenshot(it) })
                        }

                        override fun onMapScreenShot(bitmap: Bitmap?, status: Int) {}
                    })
                }
                "clearMapCache" -> result.success(null)
                "setMapCacheLimit" -> result.success(null)
                "getMapCacheLimit" -> result.success(20480)
                // ── 导航（引擎在 NaviEngine，地图视图仅作为显示层） ──
                "calcNaviRoute" -> handleCalcRoute(args, result)
                "calcTruckRoute" -> handleCalcTruckRoute(args, result)
                "calcWalkRoute" -> handleCalcWalkRoute(args, result)
                "calcRideRoute" -> handleCalcRideRoute(args, result)
                "startNavi" -> {
                    val emulator = (args["naviType"] as? Int) == 0
                    result.success(NaviEngine.startNavi(emulator))
                }
                "stopNavi" -> { NaviEngine.stopNavi(); result.success(null) }
                "startWalkNavi" -> result.success(null) // 由 calcWalkRoute + startNavi 组合
                "startCyclingNavi" -> result.success(null)
                "selectRoute" -> {
                    val index = (args["index"] as? Number)?.toInt() ?: 0
                    val routeId = NaviEngine.lastRouteIds.getOrNull(index)
                    result.success(if (routeId != null) NaviEngine.selectRoute(routeId) else false)
                }
                "getRouteList" -> result.success(NaviEngine.lastRouteIds)
                "getRoutePoints" -> {
                    // 带 index 时取第 index 条候选路线（预览切换），否则取当前路线
                    val idx = (args["index"] as? Number)?.toInt()
                    result.success(if (idx != null) NaviEngine.pathPointsAt(idx) else routePoints())
                }
                "getNaviSteps" -> result.success(routeSteps())
                "setNaviMuted" -> result.success(NaviEngine.setNaviMuted(args["muted"] as? Boolean ?: false))
                "setNaviStrategy" -> result.success(
                    NaviEngine.setNaviStrategy(
                        args["avoidCongestion"] as? Boolean ?: false,
                        args["avoidHighway"] as? Boolean ?: false,
                        args["avoidCost"] as? Boolean ?: false,
                        args["highwayFirst"] as? Boolean ?: false,
                    )
                )
                "setVehicleType" -> result.success(NaviEngine.setVehicleType(args["type"] as? String ?: "car"))
                "setNaviMapMode" -> result.success(null) // 组件导航内部处理
                "setFollowCar" -> result.success(null)
                "setNaviFollowMode" -> {
                    naviFollow = args["enabled"] as? Boolean ?: false
                    result.success(null)
                }
                // 点自绘指南针回正北
                "resetBearing" -> {
                    try {
                        map.animateCamera(CameraUpdateFactory.changeBearing(0f))
                    } catch (e: Throwable) {
                        Log.w("AmapMapView", "resetBearing failed: ${e.message}")
                    }
                    result.success(null)
                }
                "recoverNaviFollow" -> result.success(null)
                "displayOverview" -> result.success(null)
                "recoverLockMode" -> result.success(null)
                "switchParallelRoad" -> result.success(null)
                "getLocationVersion" -> result.success("AMapLocation 11.3.300")
                "getLocationDetail" -> {
                    ensureLocationClient()
                    result.success(lastDetailText.ifEmpty { null })
                }
                else -> result.notImplemented()
            }
        } catch (e: Throwable) {
            Log.e("AmapMapView", "method ${call.method} failed", e)
            result.error("MAP_ERROR", e.message, null)
        }
    }

    private fun handleCalcRoute(args: Map<*, *>, result: MethodChannel.Result) {
        val fromLat = (args["originLat"] as? Number)?.toDouble() ?: return result.success(false)
        val fromLng = (args["originLng"] as? Number)?.toDouble() ?: return result.success(false)
        val toLat = (args["destLat"] as? Number)?.toDouble() ?: return result.success(false)
        val toLng = (args["destLng"] as? Number)?.toDouble() ?: return result.success(false)
        val multi = args["multiRoute"] as? Boolean ?: true
        val waypoints = (args["waypoints"] as? List<*>)
            ?.mapNotNull { w ->
                (w as? Map<*, *>)?.let {
                    val la = (it["lat"] as? Number)?.toDouble()
                    val ln = (it["lng"] as? Number)?.toDouble()
                    if (la != null && ln != null) NaviLatLng(la, ln) else null
                }
            } ?: emptyList()
        val strategy = NaviEngine.convertStrategy(
            args["avoidCongestion"] as? Boolean ?: false,
            args["avoidHighway"] as? Boolean ?: false,
            args["avoidCost"] as? Boolean ?: false,
            false,
            multi,
        )
        var posted = NaviEngine.calculateDriveRoute(fromLat, fromLng, toLat, toLng, waypoints, strategy) { _, _ -> }
        if (!posted && multi) {
            // 多路线策略在部分机型上会被直接拒绝，退回单路线再来一次
            val single = NaviEngine.convertStrategy(false, false, false, false, false)
            posted = NaviEngine.calculateDriveRoute(fromLat, fromLng, toLat, toLng, waypoints, single) { _, _ -> }
        }
        if (!posted) {
            // 没发出去就不会有回调，主动回报失败，别让 Dart 侧干等
            channel.invokeMethod("onNaviRouteFailed", mapOf("errorCode" to -3))
        }
        result.success(posted)
    }

    private fun handleCalcTruckRoute(args: Map<*, *>, result: MethodChannel.Result) {
        val fromLat = (args["originLat"] as? Number)?.toDouble() ?: return result.success(false)
        val fromLng = (args["originLng"] as? Number)?.toDouble() ?: return result.success(false)
        val toLat = (args["destLat"] as? Number)?.toDouble() ?: return result.success(false)
        val toLng = (args["destLng"] as? Number)?.toDouble() ?: return result.success(false)
        val len = (args["vehicleLength"] as? Number)?.toDouble() ?: 0.0
        val weight = (args["vehicleWeight"] as? Number)?.toDouble() ?: 0.0
        val height = (args["vehicleHeight"] as? Number)?.toDouble() ?: 0.0
        val strategy = NaviEngine.convertStrategy(false, false, false, false, false)
        NaviEngine.calculateTruckRoute(fromLat, fromLng, toLat, toLng, strategy, len, weight, height) { ok, _ ->
            result.success(ok)
        }
    }

    private fun handleCalcWalkRoute(args: Map<*, *>, result: MethodChannel.Result) {
        val fromLat = (args["originLat"] as? Number)?.toDouble() ?: return result.success(false)
        val fromLng = (args["originLng"] as? Number)?.toDouble() ?: return result.success(false)
        val toLat = (args["destLat"] as? Number)?.toDouble() ?: return result.success(false)
        val toLng = (args["destLng"] as? Number)?.toDouble() ?: return result.success(false)
        NaviEngine.calculateWalkRoute(fromLat, fromLng, toLat, toLng) { ok, _ ->
            result.success(ok)
        }
    }

    private fun handleCalcRideRoute(args: Map<*, *>, result: MethodChannel.Result) {
        val fromLat = (args["originLat"] as? Number)?.toDouble() ?: return result.success(false)
        val fromLng = (args["originLng"] as? Number)?.toDouble() ?: return result.success(false)
        val toLat = (args["destLat"] as? Number)?.toDouble() ?: return result.success(false)
        val toLng = (args["destLng"] as? Number)?.toDouble() ?: return result.success(false)
        NaviEngine.calculateRideRoute(fromLat, fromLng, toLat, toLng) { ok, _ ->
            result.success(ok)
        }
    }

    private fun routePoints(): List<List<Double>> = NaviEngine.currentPathPoints()

    private fun routeSteps(): List<Map<String, Any?>> = NaviEngine.currentPathSteps()

    private fun invalidateTiles(result: MethodChannel.Result) {
        map.mapType = AMap.MAP_TYPE_NORMAL
        android.os.Handler(android.os.Looper.getMainLooper()).postDelayed({
            if (!destroyed) {
                applyMapType()
                result.success(null)
            }
        }, 100)
    }

    private fun applyMapType() {
        map.mapType = when {
            satelliteMode -> AMap.MAP_TYPE_SATELLITE
            darkMode -> AMap.MAP_TYPE_NIGHT
            else -> AMap.MAP_TYPE_NORMAL
        }
        // 自定义样式只在普通底图 + 非深色时启用；深色统一走 MAP_TYPE_NIGHT 兜底
        if (customStylePath != null) {
            try {
                map.setMapCustomEnable(!darkMode && !satelliteMode)
            } catch (e: Throwable) {
                Log.w("AmapMapView", "toggle custom style failed: ${e.message}")
            }
        }
    }

    // ── overlay 辅助 ──

    private fun toLatLngs(raw: Any?): List<LatLng> {
        val list = raw as? List<*> ?: return emptyList()
        return list.mapNotNull { p ->
            when (p) {
                // {lat, lng} 形式
                is Map<*, *> -> {
                    val la = (p["lat"] as? Number)?.toDouble()
                    val ln = (p["lng"] as? Number)?.toDouble()
                    if (la != null && ln != null) LatLng(la, ln) else null
                }
                // [lat, lng] 形式（测距、折线常用）
                is List<*> -> {
                    val la = (p.getOrNull(0) as? Number)?.toDouble()
                    val ln = (p.getOrNull(1) as? Number)?.toDouble()
                    if (la != null && ln != null) LatLng(la, ln) else null
                }
                else -> null
            }
        }
    }

    private fun addMarkers(args: Map<*, *>) {
        val list = args["markers"] as? List<*> ?: return
        for (m in list) {
            val mapArgs = m as? Map<*, *> ?: continue
            val lat = (mapArgs["lat"] as? Number)?.toDouble() ?: continue
            val lng = (mapArgs["lng"] as? Number)?.toDouble() ?: continue
            val options = MarkerOptions()
                .position(LatLng(lat, lng))
                .title(mapArgs["title"] as? String ?: "")
                .snippet(mapArgs["snippet"] as? String ?: "")
                .draggable(markerDraggable)
            val iconBytes = mapArgs["icon"] as? ByteArray
            val color = (mapArgs["color"] as? Number)?.toInt()
            val label = mapArgs["label"] as? String
            when {
                iconBytes != null -> {
                    val bm = BitmapFactory.decodeByteArray(iconBytes, 0, iconBytes.size)
                    options.icon(BitmapDescriptorFactory.fromBitmap(bm))
                }
                else -> options.icon(
                    BitmapDescriptorFactory.fromBitmap(
                        pinBitmap(color ?: defaultPinColor, label)
                    )
                )
            }
            // 自绘图钉的针尖在底边中点，默认按底边对齐
            options.anchor(
                (mapArgs["anchorX"] as? Number)?.toFloat() ?: 0.5f,
                (mapArgs["anchorY"] as? Number)?.toFloat() ?: 1f,
            )
            (mapArgs["rotateAngle"] as? Number)?.let { options.rotateAngle(it.toFloat()) }
            markers.add(map.addMarker(options))
        }
    }

    /** 目标点图钉：水滴造型 + 白描边 + 可选序号，缓存避免重复绘制 */
    private fun pinBitmap(color: Int, label: String? = null): Bitmap {
        val key = "$color|${label ?: ""}"
        pinCache[key]?.let { return it }

        val d = context.resources.displayMetrics.density
        val w = (30f * d).toInt().coerceAtLeast(54)
        val h = (40f * d).toInt().coerceAtLeast(72)
        val bm = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bm)

        val cx = w / 2f
        val r = w * 0.40f
        val headCy = r + 4f * d
        val tipY = h - 3f * d

        // 阴影
        val shadow = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            this.color = Color.argb(60, 0, 0, 0)
            style = Paint.Style.FILL
            maskFilter = android.graphics.BlurMaskFilter(4f * d, android.graphics.BlurMaskFilter.Blur.NORMAL)
        }
        canvas.save()
        canvas.translate(0f, 2.5f * d)
        canvas.drawPath(pinPath(cx, headCy, r, tipY), shadow)
        canvas.restore()

        val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            this.color = color
            style = Paint.Style.FILL
        }
        val path = pinPath(cx, headCy, r, tipY)
        canvas.drawPath(path, fill)

        val stroke = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            this.color = Color.WHITE
            style = Paint.Style.STROKE
            strokeWidth = 2.2f * d
        }
        canvas.drawPath(path, stroke)

        if (!label.isNullOrEmpty()) {
            val hole = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                this.color = Color.WHITE
                style = Paint.Style.FILL
            }
            canvas.drawCircle(cx, headCy, r * 0.52f, hole)
            val text = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                this.color = color
                textSize = r * 0.72f
                textAlign = Paint.Align.CENTER
                isFakeBoldText = true
                typeface = android.graphics.Typeface.DEFAULT_BOLD
            }
            val fm = text.fontMetrics
            canvas.drawText(label, cx, headCy - (fm.ascent + fm.descent) / 2f, text)
        } else {
            val hole = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                this.color = Color.WHITE
                style = Paint.Style.FILL
            }
            canvas.drawCircle(cx, headCy, r * 0.30f, hole)
        }

        pinCache[key] = bm
        return bm
    }

    private fun pinPath(cx: Float, headCy: Float, r: Float, tipY: Float): android.graphics.Path {
        val path = android.graphics.Path()
        path.moveTo(cx, tipY)
        path.quadTo(cx - r * 0.62f, headCy + r * 0.86f, cx - r, headCy)
        path.arcTo(RectF(cx - r, headCy - r, cx + r, headCy + r), 180f, 180f, false)
        path.quadTo(cx + r * 0.62f, headCy + r * 0.86f, cx, tipY)
        path.close()
        return path
    }

    private val pinCache = HashMap<String, Bitmap>()
    private val defaultPinColor = 0xFF4F6EF7.toInt()

    private fun dotBitmap(color: Int): Bitmap {
        val size = 44
        val bm = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bm)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            this.color = color
            style = Paint.Style.FILL
        }
        canvas.drawCircle(size / 2f, size / 2f, size / 2.4f, paint)
        paint.color = Color.WHITE
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = 3f
        canvas.drawCircle(size / 2f, size / 2f, size / 2.4f, paint)
        return bm
    }

    private var arrowBitmapCache: Bitmap? = null
    private fun arrowBitmap(color: Int): Bitmap {
        arrowBitmapCache?.let { return it }
        val w = 34
        val h = 34
        val bm = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bm)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.FILL
            this.color = Color.WHITE
        }
        val path = android.graphics.Path()
        path.moveTo(w / 2f, h * 0.08f)
        path.lineTo(w - 5f, h * 0.78f)
        path.lineTo(w / 2f, h * 0.60f)
        path.lineTo(5f, h * 0.78f)
        path.close()
        canvas.drawPath(path, paint)
        paint.strokeWidth = 3f
        paint.style = Paint.Style.STROKE
        paint.color = color
        canvas.drawPath(path, paint)
        arrowBitmapCache = bm
        return bm
    }

    private fun animateMarker(marker: Marker, path: List<LatLng>, durationMs: Long) {
        if (path.size < 2) return
        val handler = android.os.Handler(android.os.Looper.getMainLooper())
        val startTime = System.currentTimeMillis()
        val step = object : Runnable {
            var idx = 0
            var segmentStart = startTime
            override fun run() {
                if (destroyed || idx >= path.size - 1) return
                val now = System.currentTimeMillis()
                val segDuration = (durationMs / (path.size - 1)).coerceAtLeast(50)
                val t = ((now - segmentStart).toFloat() / segDuration).coerceIn(0f, 1f)
                val a = path[idx]
                val b = path[(idx + 1).coerceAtMost(path.size - 1)]
                val lat = a.latitude + (b.latitude - a.latitude) * t
                val lng = a.longitude + (b.longitude - a.longitude) * t
                marker.position = LatLng(lat, lng)
                if (t >= 1f) {
                    idx++
                    segmentStart = now
                }
                handler.postDelayed(this, 16)
            }
        }
        handler.post(step)
    }

    private fun decodeImage(path: String): Bitmap? = try {
        BitmapFactory.decodeFile(path)
    } catch (e: Throwable) {
        null
    }

    private fun saveScreenshot(bitmap: Bitmap): String {
        val dir = File(context.cacheDir, "map_screenshots")
        dir.mkdirs()
        // 清理旧截图
        val old = dir.listFiles()
        if (old != null && old.size > 10) {
            old.sortedBy { it.lastModified() }.take(old.size - 10).forEach { it.delete() }
        }
        val f = File(dir, "map_${System.currentTimeMillis()}.png")
        FileOutputStream(f).use { out ->
            bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)
        }
        return f.absolutePath
    }

    private fun emitDrag(method: String, marker: Marker) {
        channel.invokeMethod(
            method,
            mapOf("lat" to marker.position.latitude, "lng" to marker.position.longitude),
        )
    }

    // ── 生命周期 ──

    override fun getView(): View = mapView

    override fun dispose() {
        destroyed = true
        channel.setMethodCallHandler(null)
        try {
            sensorManager?.unregisterListener(headingSensorListener)
        } catch (_: Throwable) {
        }
        NaviEngine.removeChannel(channel)
        locationClient?.unRegisterLocationListener(locationListener)
        locationClient?.onDestroy()
        locationClient = null
        mapView.onDestroy()
    }

    companion object {
        /** 进程内缓存，避免每次重建视图都读一次 SharedPreferences */
        private var _storedApiKey: String? = null

        /** Flutter 侧提前下发 Key（地图视图创建之前） */
        @JvmStatic
        fun preSetApiKey(context: Context, key: String) {
            _storedApiKey = key
            MapsInitializer.setApiKey(key)
            NaviEngine.setApiKey(context, key)
        }

        /** 从 Flutter shared_preferences 兜底读取 Web 服务 Key（key: flutter.amap_native_api_key） */
        @JvmStatic
        fun loadApiKeyFromPrefs(context: Context) {
            try {
                val prefs = context.getSharedPreferences(
                    "FlutterSharedPreferences",
                    Context.MODE_PRIVATE,
                )
                var key = prefs.getString("flutter.amap_native_api_key", null)
                if (key.isNullOrBlank()) {
                    key = context.getSharedPreferences(
                        context.packageName + "_preferences",
                        Context.MODE_PRIVATE,
                    ).getString("amap_native_api_key", null)
                }
                if (!key.isNullOrBlank()) {
                    _storedApiKey = key
                    MapsInitializer.setApiKey(key)
                    NaviEngine.setApiKey(context, key)
                    Log.i("AmapMapView", "api key loaded from prefs")
                } else {
                    Log.w("AmapMapView", "no amap api key in prefs")
                }
            } catch (e: Throwable) {
                Log.e("AmapMapView", "load api key failed: ${e.message}")
            }
        }
    }
}
