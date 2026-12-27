package com.example.playeragent.ui

import android.content.Context
import android.graphics.Color
import android.os.Handler
import android.os.Looper
import android.view.View
import androidx.recyclerview.widget.LinearLayoutManager
import com.example.playeragent.logging.LogBuffer
import com.example.playeragent.logging.RecentLogWindow
import java.util.concurrent.atomic.AtomicBoolean
import android.view.ViewGroup
import android.widget.TextView
import androidx.recyclerview.widget.RecyclerView

class PlayerLogAdapter : RecyclerView.Adapter<PlayerLogAdapter.LogViewHolder>() {
    private val items = ArrayList<String>(MAX_ROWS)
    private var nextId = 0L

    init { setHasStableIds(true) }

    override fun getItemId(position: Int): Long = nextId - items.size + position

    internal fun refresh(read: (Long) -> RecentLogWindow.Changes): Boolean {
        val change = read(nextId)
        val removed = (change.firstId - (nextId - items.size)).coerceIn(0L, items.size.toLong()).toInt()
        if (removed == 0 && change.added.isEmpty()) {
            nextId = change.nextId
            return false
        }
        if (removed > 0) items.subList(0, removed).clear()
        val retained = items.size
        items.addAll(change.added)
        nextId = change.nextId
        if (removed > 0) notifyItemRangeRemoved(0, removed)
        if (change.added.isNotEmpty()) notifyItemRangeInserted(retained, change.added.size)
        return true
    }

    override fun onCreateViewHolder(parent: ViewGroup, viewType: Int): LogViewHolder {
        val density = parent.resources.displayMetrics.density
        return LogViewHolder(TextView(parent.context).apply {
            textSize = 11f
            setTextColor(Color.rgb(215, 218, 224))
            setPadding((8 * density).toInt(), (3 * density).toInt(), (8 * density).toInt(), (3 * density).toInt())
            setTextIsSelectable(true)
        })
    }

    override fun onBindViewHolder(holder: LogViewHolder, position: Int) {
        holder.textView.text = items[position]
    }

    override fun getItemCount(): Int = items.size

    class LogViewHolder(val textView: TextView) : RecyclerView.ViewHolder(textView)

    companion object {
        const val MAX_ROWS = 300
    }
}

/** Attached only while the diagnostic page is on screen. The producer
 * can request a refresh on any thread without posting one task per row. */
internal class PlayerLogView @JvmOverloads constructor(
    context: Context,
    private val read: (Long) -> RecentLogWindow.Changes = LogBuffer::changesSince
) : RecyclerView(context) {
    private val rows = PlayerLogAdapter()
    private val main = Handler(Looper.getMainLooper())
    private val pending = AtomicBoolean()
    @Volatile private var active = false
    private val update = Runnable {
        pending.set(false)
        if (active) refresh()
    }

    init {
        layoutManager = LinearLayoutManager(context)
        adapter = rows
        itemAnimator = null
        setHasFixedSize(true)
    }

    fun requestRefresh() {
        if (active && pending.compareAndSet(false, true)) main.postDelayed(update, 100L)
    }

    internal fun refresh() {
        val follow = rows.itemCount == 0 ||
            (scrollState == SCROLL_STATE_IDLE && !canScrollVertically(1))
        if (rows.refresh(read) && follow && rows.itemCount > 0) {
            scrollToPosition(rows.itemCount - 1)
        }
    }

    private fun updateActive() {
        val visible = isShown && windowVisibility == VISIBLE
        if (active == visible) return
        active = visible
        if (visible) {
            requestRefresh()
        } else {
            clearPending()
        }
    }

    private fun clearPending() {
        main.removeCallbacks(update)
        pending.set(false)
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        updateActive()
    }

    override fun onDetachedFromWindow() {
        active = false
        clearPending()
        super.onDetachedFromWindow()
    }

    override fun onVisibilityChanged(changedView: View, visibility: Int) {
        super.onVisibilityChanged(changedView, visibility)
        if (isAttachedToWindow) updateActive()
    }

    override fun onWindowVisibilityChanged(visibility: Int) {
        super.onWindowVisibilityChanged(visibility)
        if (isAttachedToWindow) updateActive()
    }
}
