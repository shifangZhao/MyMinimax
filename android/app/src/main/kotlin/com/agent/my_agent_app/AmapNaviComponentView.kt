package com.agent.my_agent_app

import android.content.Context
import android.view.View
import com.amap.api.navi.AMapNaviView
import com.amap.api.navi.AMapNaviViewListener
import com.amap.api.navi.AMapNaviViewOptions
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.platform.PlatformView

/**
 * 组件导航 PlatformView — 封装官方 AMapNaviView。
 *
 * 官方组件自带完整导航 UI：转向牌、车道线、路口放大图、剩余距离/时间、
 * 全览/锁车按钮、夜间模式等。语音使用 SDK 内置 TTS（NaviEngine 开启）。
 */
class AmapNaviComponentView(
    context: Context,
    private val channel: MethodChannel,
    creationParams: Any?,
) : PlatformView, MethodChannel.MethodCallHandler {

    private val naviView: AMapNaviView = AMapNaviView(context)
    private val darkMode: Boolean

    private val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())

    private fun send(method: String, args: Map<String, Any?> = emptyMap()) {
        if (android.os.Looper.myLooper() == android.os.Looper.getMainLooper()) {
            channel.invokeMethod(method, args)
        } else {
            mainHandler.post { channel.invokeMethod(method, args) }
        }
    }

    private val viewListener = object : AMapNaviViewListener {
        override fun onNaviSetting() {
            send("onNaviSetting")
        }

        override fun onNaviCancel() {
            // 组件内置取消按钮 → 结束导航并通知 Dart
            NaviEngine.stopNavi()
            send("onNaviExit")
        }

        override fun onNaviBackClick(): Boolean {
            NaviEngine.stopNavi()
            send("onNaviExit")
            return true // 已自行处理返回
        }

        override fun onNaviMapMode(mode: Int) {}

        override fun onNaviTurnClick() {}

        override fun onNextRoadClick() {}

        override fun onScanViewButtonClick() {}

        override fun onLockMap(isLock: Boolean) {}

        override fun onNaviViewLoaded() {
            send("onNaviViewLoaded")
        }

        override fun onMapTypeChanged(type: Int) {}

        override fun onNaviViewShowMode(mode: Int) {}

        override fun onStopSpeaking() {}

        override fun onViewTypeChanged(pageType: com.amap.api.navi.AmapPageType?) {}

        override fun onAMapNaviViewExit() {}

        override fun onStrategyChanged(strategy: Int) {}

        override fun onBroadcastModeChanged(mode: Int) {}

        override fun onDayAndNightModeChanged(mode: Int) {}

        override fun onScaleAutoChanged(auto: Boolean) {}

        override fun onListenToVoiceDuringCallChanged(enabled: Boolean) {}

        override fun onControlMusicVolumeModeChanged(mode: Int) {}

        override fun onEagleChanged(enabled: Boolean) {}

        override fun onNaviRouteHighlightChange(routeId: Long, index: Int) {}
    }

    init {
        val params = creationParams as? Map<*, *>
        darkMode = params?.get("darkMode") as? Boolean ?: false
        NaviEngine.ensureInit(context.applicationContext)
        NaviEngine.addChannel(channel)

        try {
            val options = naviView.viewOptions ?: AMapNaviViewOptions()
            options.setNaviNight(darkMode)
            options.setAutoNaviViewNightMode(true)
            // 官方那套转向牌/底栏/按钮全部关掉，改由 Flutter 侧自绘 HUD
            // （视觉统一 + 少一堆原生自定义 View 每帧重绘）
            options.setLayoutVisible(false)
            options.setTrafficBarEnabled(false)
            options.setLaneInfoShow(false)
            options.setAutoLockCar(true)
            options.setAutoChangeZoom(false)
            options.setAutoDisplayOverview(false)
            options.setSettingMenuEnabled(false)
            naviView.viewOptions = options
        } catch (e: Throwable) {
            android.util.Log.w("AmapNaviComponentView", "options: ${e.message}")
        }
        naviView.setAMapNaviViewListener(viewListener)
        naviView.onCreate(null)
        // 之前漏了 onResume，组件内部的渲染/传感器可能一直处于暂停态
        try {
            naviView.onResume()
        } catch (e: Throwable) {
            android.util.Log.w("AmapNaviComponentView", "onResume: ${e.message}")
        }
        // 导航态地图默认渲染帧率偏低，拉到 60 并关掉多余 UI
        try {
            naviView.map?.setRenderFps(60)
            naviView.map?.uiSettings?.isZoomControlsEnabled = false
        } catch (e: Throwable) {
            android.util.Log.w("AmapNaviComponentView", "map tuning: ${e.message}")
        }
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "stopNavi" -> {
                NaviEngine.stopNavi()
                result.success(null)
            }
            "setMuted" -> {
                result.success(NaviEngine.setNaviMuted(call.arguments as? Boolean ?: false))
            }
            "setDarkMode" -> {
                try {
                    naviView.viewOptions.setNaviNight(call.arguments as? Boolean ?: false)
                } catch (e: Throwable) {
                    android.util.Log.w("AmapNaviComponentView", "setDarkMode: ${e.message}")
                }
                result.success(null)
            }
            "exit" -> {
                NaviEngine.stopNavi()
                send("onNaviExit")
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    override fun getView(): View = naviView

    override fun dispose() {
        channel.setMethodCallHandler(null)
        NaviEngine.removeChannel(channel)
        try {
            naviView.onPause()
        } catch (_: Throwable) {
        }
        naviView.onDestroy()
    }
}
