package com.agent.my_agent_app

import android.content.Context
import com.amap.api.navi.AMapNavi
import com.amap.api.navi.AMapNaviListener
import com.amap.api.navi.enums.NaviType
import com.amap.api.navi.model.AMapCarInfo
import com.amap.api.navi.model.AMapLaneInfo
import com.amap.api.navi.model.AMapNaviCross
import com.amap.api.navi.model.AMapNaviLocation
import com.amap.api.navi.model.AMapNaviPath
import com.amap.api.navi.model.AMapNaviTrafficFacilityInfo
import com.amap.api.navi.model.AMapServiceAreaInfo
import com.amap.api.navi.model.AMapNaviCameraInfo
import com.amap.api.navi.model.AMapNaviRouteNotifyData
import com.amap.api.navi.model.AMapModelCross
import com.amap.api.navi.model.AimLessModeStat
import com.amap.api.navi.model.AimLessModeCongestionInfo
import com.amap.api.navi.model.AMapCalcRouteResult
import com.amap.api.navi.model.NaviInfo
import com.amap.api.navi.model.NaviLatLng
import io.flutter.plugin.common.MethodChannel

/**
 * 导航引擎单例 — 封装 AMapNavi 11.3 标准版。
 *
 * - AMapNavi 是全局单例；地图视图与导航组件视图共享同一实例
 * - 事件统一经 [listeners] 分发给所有注册的 Flutter 通道
 * - 语音使用 SDK 内置 TTS（setUseInnerVoice），无需外部 TTS 服务
 */
object NaviEngine {

    private var navi: AMapNavi? = null
    private var appContext: Context? = null
    private var naviKey: String? = null

    /** 导航 SDK 的 Key 必须在 getInstance 之前设置 */
    fun setApiKey(context: Context, key: String) {
        naviKey = key
        try {
            AMapNavi.setApiKey(context.applicationContext, key)
        } catch (e: Throwable) {
            android.util.Log.w("NaviEngine", "AMapNavi.setApiKey failed: ${e.message}")
        }
    }

    /** 视图通道监听器：导航事件转发 */
    private val listeners = mutableSetOf<MethodChannel>()

    /** 最近一次算路的路线 ID（顺序即多路线卡片顺序） */
    var lastRouteIds: List<Int> = emptyList()
        private set

    /** 当前是否处于导航中 */
    var isNavigating = false
        private set

    fun ensureInit(context: Context): AMapNavi {
        if (navi == null) {
            appContext = context.applicationContext
            naviKey?.let { key ->
                try {
                    AMapNavi.setApiKey(context.applicationContext, key)
                } catch (e: Throwable) {
                    android.util.Log.w("NaviEngine", "AMapNavi.setApiKey failed: ${e.message}")
                }
            }
            val instance = AMapNavi.getInstance(context.applicationContext)
            try {
                instance.setUseInnerVoice(true)
            } catch (e: Throwable) {
                android.util.Log.w("NaviEngine", "inner voice unavailable: ${e.message}")
            }
            instance.addAMapNaviListener(naviListener)
            navi = instance
        }
        return navi!!
    }

    /** 导航信息节流用 */
    private var lastInfoEmitMs = 0L
    private var lastInfoKey: String? = null

    fun addChannel(channel: MethodChannel) {
        listeners.add(channel)
    }

    fun removeChannel(channel: MethodChannel) {
        listeners.remove(channel)
    }

    private val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())

    /** 导航回调可能来自子线程，MethodChannel 必须在主线程调用 */
    private fun onMain(block: () -> Unit) {
        if (android.os.Looper.myLooper() == android.os.Looper.getMainLooper()) {
            block()
        } else {
            mainHandler.post(block)
        }
    }

    private fun emit(method: String, vararg args: Pair<String, Any?>) {
        val payload: Map<String, Any?> = if (args.isEmpty()) emptyMap() else args.toMap()
        val channels = listeners.toList()
        onMain {
            for (ch in channels) {
                ch.invokeMethod(method, payload)
            }
        }
    }

    private fun emitMap(method: String, payload: Map<String, Any?>) {
        val channels = listeners.toList()
        onMain {
            for (ch in channels) {
                ch.invokeMethod(method, payload)
            }
        }
    }

    // ── 策略 ──

    /** 当前策略开关（setNaviStrategy 设置，算路时未显式传参则复用） */
    private var flagAvoidCongestion = false
    private var flagAvoidHighway = false
    private var flagAvoidCost = false
    private var flagHighwayFirst = false

    fun setNaviStrategy(
        avoidCongestion: Boolean,
        avoidHighway: Boolean,
        avoidCost: Boolean,
        highwayFirst: Boolean,
    ): Boolean {
        flagAvoidCongestion = avoidCongestion
        flagAvoidHighway = avoidHighway
        flagAvoidCost = avoidCost
        flagHighwayFirst = highwayFirst
        return true
    }

    /** 用当前保存的策略开关生成策略码 */
    fun currentStrategy(multi: Boolean = true): Int =
        convertStrategy(flagAvoidCongestion, flagAvoidHighway, flagAvoidCost, flagHighwayFirst, multi)

    /** strategyConvert(避拥堵, 不走高速, 省钱, 高速优先, 多路线) → 策略码 */
    fun convertStrategy(
        avoidCongestion: Boolean, avoidHighway: Boolean,
        avoidCost: Boolean, highwayFirst: Boolean, multi: Boolean,
    ): Int {
        val n = navi ?: ensureInit(appContext ?: return 0)
        return n.strategyConvert(avoidCongestion, avoidHighway, avoidCost, highwayFirst, multi)
    }

    // ── 算路 ──

    fun calculateDriveRoute(
        fromLat: Double, fromLng: Double,
        toLat: Double, toLng: Double,
        wayPoints: List<NaviLatLng>,
        strategy: Int,
        onResult: (ok: Boolean, errCode: Int) -> Unit,
    ): Boolean {
        val n = navi ?: return false
        val from = arrayListOf(NaviLatLng(fromLat, fromLng))
        val to = arrayListOf(NaviLatLng(toLat, toLng))
        val wp = if (wayPoints.isEmpty()) null else ArrayList(wayPoints)
        pendingRouteCallback = onResult
        val ok = n.calculateDriveRoute(from, to, wp, strategy)
        android.util.Log.i("NaviEngine", "calculateDriveRoute posted=$ok strategy=$strategy startNaviReady=${n.naviPath != null}")
        return ok
    }

    fun calculateTruckRoute(
        fromLat: Double, fromLng: Double,
        toLat: Double, toLng: Double,
        strategy: Int,
        vehicleLength: Double = 0.0,
        vehicleWeight: Double = 0.0,
        vehicleHeight: Double = 0.0,
        onResult: (ok: Boolean, errCode: Int) -> Unit,
    ): Boolean {
        val n = navi ?: return false
        val carInfo = AMapCarInfo()
        carInfo.carType = "1" // 货车
        carInfo.isRestriction = true
        if (vehicleLength > 0) carInfo.vehicleLength = vehicleLength.toString()
        if (vehicleWeight > 0) carInfo.vehicleWeight = vehicleWeight.toString()
        if (vehicleHeight > 0) carInfo.vehicleHeight = vehicleHeight.toString()
        n.setCarInfo(carInfo)
        val from = arrayListOf(NaviLatLng(fromLat, fromLng))
        val to = arrayListOf(NaviLatLng(toLat, toLng))
        val ok = n.calculateDriveRoute(from, to, null, strategy)
        pendingRouteCallback = onResult
        return ok
    }

    fun calculateWalkRoute(
        fromLat: Double, fromLng: Double,
        toLat: Double, toLng: Double,
        onResult: (ok: Boolean, errCode: Int) -> Unit,
    ): Boolean {
        val n = navi ?: return false
        val ok = n.calculateWalkRoute(NaviLatLng(fromLat, fromLng), NaviLatLng(toLat, toLng))
        pendingRouteCallback = onResult
        return ok
    }

    fun calculateRideRoute(
        fromLat: Double, fromLng: Double,
        toLat: Double, toLng: Double,
        onResult: (ok: Boolean, errCode: Int) -> Unit,
    ): Boolean {
        val n = navi ?: return false
        val ok = n.calculateRideRoute(NaviLatLng(fromLat, fromLng), NaviLatLng(toLat, toLng))
        pendingRouteCallback = onResult
        return ok
    }

    fun startNavi(emulator: Boolean): Boolean {
        val n = navi ?: return false
        lastInfoKey = null
        lastInfoEmitMs = 0L
        val ok = n.startNavi(if (emulator) NaviType.EMULATOR else NaviType.GPS)
        android.util.Log.i("NaviEngine", "startNavi emulator=$emulator ok=$ok naviPath=${n.naviPath != null}")
        if (ok) isNavigating = true
        return ok
    }

    fun stopNavi() {
        navi?.stopNavi()
        isNavigating = false
        emit("onNaviStopped")
    }

    fun selectRoute(routeId: Int): Boolean {
        val n = navi ?: return false
        return try {
            val ok = n.selectRouteId(routeId)
            android.util.Log.i(
                "NaviEngine",
                "selectRoute id=$routeId ok=$ok len=${n.naviPath?.allLength} paths=${n.naviPaths?.keys}",
            )
            ok
        } catch (e: Throwable) {
            android.util.Log.w("NaviEngine", "selectRoute failed: ${e.message}")
            false
        }
    }

    fun setVehicleType(type: String): Boolean {
        val n = navi ?: return false
        return try {
            val carInfo = AMapCarInfo()
            when (type) {
                "truck" -> carInfo.carType = "1"
                "motorcycle" -> carInfo.carType = "2"
                "electric" -> carInfo.carType = "3"
                else -> carInfo.carType = "0"
            }
            n.setCarInfo(carInfo)
            true
        } catch (e: Throwable) {
            false
        }
    }

    fun setNaviMuted(muted: Boolean): Boolean {
        val n = navi ?: return false
        return try {
            n.setUseInnerVoice(!muted)
            true
        } catch (e: Throwable) {
            false
        }
    }

    // ── 路线数据（供地图层绘制） ──

    /** 当前选中路线的完整坐标串 [[lat,lng], ...] */
    fun currentPathPoints(): List<List<Double>> {
        val path = navi?.naviPath ?: return emptyList()
        return try {
            path.coordList.orEmpty().map { listOf(it.latitude, it.longitude) }
        } catch (e: Throwable) {
            emptyList()
        }
    }

    /**
     * 取离 (lat,lng) 最近的那段路线方向（度，正北 0 顺时针）。
     * GPS 很慢时用它让车标先按路的走向转，转弯时不会等到下一秒定位才动。
     */
    fun bearingAt(lat: Double, lng: Double): Float {
        val pts = currentPathPoints()
        if (pts.size < 2) return -1f
        var bestI = 0
        var bestD = Double.MAX_VALUE
        for (i in pts.indices) {
            val dLat = pts[i][0] - lat
            val dLng = pts[i][1] - lng
            val d = dLat * dLat + dLng * dLng
            if (d < bestD) {
                bestD = d
                bestI = i
            }
        }
        val a = pts[bestI]
        val b = if (bestI + 1 < pts.size) pts[bestI + 1] else pts[bestI - 1]
        return bearingDeg(a[0], a[1], b[0], b[1])
    }

    private fun bearingDeg(lat1: Double, lng1: Double, lat2: Double, lng2: Double): Float {
        val rad = Math.PI / 180.0
        val dLng = (lng2 - lng1) * rad
        val y = Math.sin(dLng) * Math.cos(lat2 * rad)
        val x = Math.cos(lat1 * rad) * Math.sin(lat2 * rad) -
            Math.sin(lat1 * rad) * Math.cos(lat2 * rad) * Math.cos(dLng)
        var deg = Math.toDegrees(Math.atan2(y, x)).toFloat()
        if (deg < 0f) deg += 360f
        return deg
    }

    /**
     * 第 index 条候选路线的坐标串（预览切换用）。
     * selectRouteId 之后 naviPath 不一定立刻变，所以这里直接按 routeId 去 naviPaths 里取，
     * 取不到再退回当前路线。
     */
    fun pathPointsAt(index: Int): List<List<Double>> {
        val n = navi ?: return emptyList()
        return try {
            val routeId = lastRouteIds.getOrNull(index)
            val path = (if (routeId != null) n.naviPaths?.get(routeId) else null) ?: n.naviPath ?: return emptyList()
            path.coordList.orEmpty().map { listOf(it.latitude, it.longitude) }
        } catch (e: Throwable) {
            emptyList()
        }
    }

    /** 当前路线的分段信息（转向类型 / 道路名 / 距离 / 时间） */
    fun currentPathSteps(): List<Map<String, Any?>> {
        val path = navi?.naviPath ?: return emptyList()
        return try {
            path.steps.orEmpty().mapIndexed { i, s ->
                val link = s.links?.firstOrNull()
                mapOf(
                    "index" to i,
                    "roadName" to (link?.roadName ?: ""),
                    "distance" to s.length,
                    "time" to s.time,
                    "iconType" to s.iconType,
                    "startIndex" to s.startIndex,
                    "endIndex" to s.endIndex,
                )
            }
        } catch (e: Throwable) {
            emptyList()
        }
    }

    // ── 回调转发 ──

    private var pendingRouteCallback: ((ok: Boolean, errCode: Int) -> Unit)? = null

    private val naviListener = object : AMapNaviListener {
        override fun onInitNaviFailure() {
            android.util.Log.e("NaviEngine", "navi init failure")
        }

        override fun onInitNaviSuccess() {}

        override fun onStartNavi(type: Int) {
            isNavigating = true
            emit("onNaviStarted", "type" to type)
        }

        override fun onTrafficStatusUpdate() {}

        override fun onLocationChange(location: AMapNaviLocation?) {
            if (location == null) return
            val coord = location.coord
            emit(
                "onNaviLocation",
                "lat" to coord.latitude,
                "lng" to coord.longitude,
                "speed" to location.speed,
                "bearing" to location.bearing,
            )
        }

        override fun onGetNavigationText(type: Int, text: String?) {
            emit("onNaviTtsText", "text" to (text ?: ""), "type" to type)
        }

        override fun onGetNavigationText(text: String?) {
            emit("onNaviTtsText", "text" to (text ?: ""), "type" to 0)
        }

        override fun onEndEmulatorNavi() {}

        override fun onArriveDestination() {
            isNavigating = false
            emit("onNaviArriveDestination")
        }

        override fun onCalculateRouteFailure(errorCode: Int) {
            android.util.Log.w("NaviEngine", "onCalculateRouteFailure code=$errorCode")
            emit("onNaviRouteFailed", "errorCode" to errorCode)
            pendingRouteCallback?.invoke(false, errorCode)
            pendingRouteCallback = null
        }

        override fun onCalculateRouteFailure(result: AMapCalcRouteResult) {
            android.util.Log.w("NaviEngine", "onCalculateRouteFailure code=${result.errorCode} desc=${result.errorDescription}")
            emit("onNaviRouteFailed", "errorCode" to result.errorCode)
            pendingRouteCallback?.invoke(false, result.errorCode)
            pendingRouteCallback = null
        }

        override fun onGpsSignalWeak(isWeak: Boolean) {
            emit("onGpsSignalWeak", "weak" to isWeak)
        }

        override fun onReCalculateRouteForYaw() {
            emit("onNaviRecalculate", "type" to "yaw")
        }

        override fun onReCalculateRouteForTrafficJam() {
            emit("onNaviRecalculate", "type" to "traffic")
        }

        override fun onArrivedWayPoint(wayID: Int) {
            emit("onArrivedWayPoint", "index" to wayID)
        }

        override fun onGpsOpenStatus(enabled: Boolean) {}

        override fun onNaviInfoUpdate(naviInfo: NaviInfo) {
            // 导航信息每秒刷新多次，全部透传到 Dart 会持续触发重建 → 卡顿。
            // 去重 + 500ms 节流，只把有意义的数值变化送过去。
            val now = System.currentTimeMillis()
            val key = listOf(
                naviInfo.currentRoadName, naviInfo.nextRoadName, naviInfo.iconType,
                naviInfo.curStepRetainDistance / 10, naviInfo.pathRetainTime / 10,
            ).joinToString("|")
            if (key == lastInfoKey || now - lastInfoEmitMs < 500) return
            lastInfoKey = key
            lastInfoEmitMs = now
            emit(
                "onNaviInfoUpdate",
                "roadName" to naviInfo.currentRoadName,
                "distanceRemain" to naviInfo.pathRetainDistance,
                "timeRemain" to naviInfo.pathRetainTime,
                "nextRoad" to naviInfo.nextRoadName,
                "iconType" to naviInfo.iconType,
                "curStepDistance" to naviInfo.curStepRetainDistance,
                "speed" to naviInfo.currentSpeed,
            )
        }

        override fun updateCameraInfo(cameraInfo: Array<com.amap.api.navi.model.AMapNaviCameraInfo>?) {}

        override fun updateIntervalCameraInfo(
            camera1: com.amap.api.navi.model.AMapNaviCameraInfo?,
            camera2: com.amap.api.navi.model.AMapNaviCameraInfo?,
            p2: Int,
        ) {}

        override fun onServiceAreaUpdate(serviceAreas: Array<out AMapServiceAreaInfo>?) {}

        override fun showCross(cross: AMapNaviCross?) {
            emit("onNaviCrossUpdate", "visible" to true)
        }

        override fun hideCross() {
            emit("onNaviCrossUpdate", "visible" to false)
        }

        override fun showModeCross(cross: AMapModelCross?) {}

        override fun hideModeCross() {}

        override fun showLaneInfo(laneInfos: Array<out AMapLaneInfo>?, laneBackground: ByteArray?, laneRecommendInfo: ByteArray?) {}

        override fun showLaneInfo(laneInfo: AMapLaneInfo?) {}

        override fun hideLaneInfo() {}

        override fun onCalculateRouteSuccess(routeIds: IntArray) {
            isNavigating = false
            // 必须排序：Dart 侧方案卡按下标传 index，HashMap 的 key 顺序是乱的
            lastRouteIds = routeIds.sorted()
            emitRouteCalculated()
            pendingRouteCallback?.invoke(true, 0)
            pendingRouteCallback = null
        }

        override fun onCalculateRouteSuccess(result: AMapCalcRouteResult) {
            isNavigating = false
            lastRouteIds = (navi?.naviPaths?.keys ?: emptySet()).sorted()
            emitRouteCalculated()
            pendingRouteCallback?.invoke(true, 0)
            pendingRouteCallback = null
        }

        override fun notifyParallelRoad(type: Int) {
            emit("onParallelRoad", "type" to type)
        }

        override fun OnUpdateTrafficFacility(info: AMapNaviTrafficFacilityInfo?) {}

        override fun OnUpdateTrafficFacility(infos: Array<out AMapNaviTrafficFacilityInfo>?) {}

        override fun updateAimlessModeStatistics(stat: AimLessModeStat?) {}

        override fun updateAimlessModeCongestionInfo(info: AimLessModeCongestionInfo?) {}

        override fun onPlayRing(playRing: Int) {}

        override fun onNaviRouteNotify(data: AMapNaviRouteNotifyData?) {}
    }

    private fun emitRouteCalculated() {
        val navi = navi ?: return
        val paths: HashMap<Int, AMapNaviPath> = navi.naviPaths ?: HashMap()
        val path = navi.naviPath ?: paths.values.firstOrNull()
        emitMap(
            "onNaviRouteCalculated",
            mapOf(
                "distance" to (path?.allLength ?: 0),
                "duration" to (path?.allTime ?: 0),
                "tollCost" to (path?.tollCost ?: 0),
                "routeCount" to paths.size,
                "routeSummary" to paths.entries.sortedBy { it.key }.map {
                    mapOf(
                        "index" to it.key,
                        "routeId" to it.key,
                        "distance" to it.value.allLength,
                        "duration" to it.value.allTime,
                        "tollCost" to it.value.tollCost,
                    )
                },
            ),
        )
    }
}
