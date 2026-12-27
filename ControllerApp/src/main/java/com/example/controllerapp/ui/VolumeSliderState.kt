package com.example.controllerapp.ui

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue

/** Remote acknowledgements may update playback while the local edit stays authoritative. */
internal class VolumeSliderState {
    var draggedValue by mutableStateOf<Float?>(null)
        private set

    class Pending(val value: Int)
    var pending by mutableStateOf<Pending?>(null)
        private set
    private var acceptedPreview: Int? = null

    fun displayedValue(current: Int, maximum: Int): Float =
        (draggedValue ?: pending?.value?.toFloat() ?: current.toFloat())
            .coerceIn(0f, maximum.coerceAtLeast(0).toFloat())

    fun drag(value: Float) {
        if (!value.isFinite()) return
        pending = null
        draggedValue = value
    }

    fun target(maximum: Int): Int? = if (maximum <= 0) null
        else draggedValue?.toInt()?.coerceIn(0, maximum)

    fun preview(expected: Int, maximum: Int, send: (Int) -> Boolean) {
        if (target(maximum) != expected || expected == acceptedPreview) return
        if (send(expected)) acceptedPreview = expected
    }

    fun finish(current: Int, maximum: Int, send: (Int) -> Boolean = { true }): Int? {
        val finalValue = target(maximum) ?: return null
        // A queued preview is already the desired command. A rejected one
        // gets another opportunity on release. Never replay the remote value.
        val queued = acceptedPreview == finalValue || send(finalValue)
        cancel()
        if (queued && current != finalValue) pending = Pending(finalValue)
        return finalValue.takeIf { queued }
    }

    fun clearPending(token: Pending) {
        if (pending === token) pending = null
    }

    fun cancel() {
        acceptedPreview = null
        pending = null
        draggedValue = null
    }
}
