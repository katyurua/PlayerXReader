package com.katyurua.playerxreader

import android.content.Context
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory

/**
 * Hardware zero-copy `SurfaceView` exposed to Flutter as a PlatformView.
 * Attaches its underlying Android [Surface] directly to `mpv-android`'s `MPVLib`.
 */
class MpvSurfaceView(
    context: Context,
    private val mpvHandler: MpvPlayerHandler,
) : PlatformView, SurfaceHolder.Callback {

    private val surfaceView = SurfaceView(context).apply {
        holder.addCallback(this@MpvSurfaceView)
        mpvHandler.registerSurfaceView(this)
    }

    override fun getView(): View = surfaceView

    override fun surfaceCreated(holder: SurfaceHolder) {
        mpvHandler.attachSurface(holder.surface)
    }

    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
        mpvHandler.onSurfaceSizeChanged(width, height)
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        mpvHandler.detachSurface()
    }

    override fun dispose() {
        surfaceView.visibility = View.GONE
        mpvHandler.unregisterSurfaceView(surfaceView)
        surfaceView.holder.removeCallback(this)
        mpvHandler.detachSurface()
    }
}

class MpvSurfaceViewFactory(
    private val mpvHandler: MpvPlayerHandler,
) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView {
        return MpvSurfaceView(context, mpvHandler)
    }
}
