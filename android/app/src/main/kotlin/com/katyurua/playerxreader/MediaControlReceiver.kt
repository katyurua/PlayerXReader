package com.katyurua.playerxreader

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

class MediaControlReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action ?: return
        PlaybackForegroundService.handleExternalAction(context, action)
    }
}
