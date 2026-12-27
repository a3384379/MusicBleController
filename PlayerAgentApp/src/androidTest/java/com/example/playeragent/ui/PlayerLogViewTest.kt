package com.example.playeragent.ui

import android.content.Context
import android.view.View
import androidx.recyclerview.widget.LinearLayoutManager
import androidx.recyclerview.widget.RecyclerView
import androidx.test.core.app.ApplicationProvider
import androidx.test.platform.app.InstrumentationRegistry
import com.example.playeragent.logging.RecentLogWindow
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PlayerLogViewTest {
    @Test fun duplicateLinesKeepTheirIdsAndOnlyActualChangesNotifyRecycler() {
        InstrumentationRegistry.getInstrumentation().runOnMainSync {
            val source = RecentLogWindow(300)
            val adapter = PlayerLogAdapter()
            val events = mutableListOf<String>()
            adapter.registerAdapterDataObserver(object : RecyclerView.AdapterDataObserver() {
                override fun onChanged() { error("whole list refreshed") }
                override fun onItemRangeRemoved(positionStart: Int, itemCount: Int) {
                    events += "-$positionStart/$itemCount"
                }
                override fun onItemRangeInserted(positionStart: Int, itemCount: Int) {
                    events += "+$positionStart/$itemCount"
                }
            })
            repeat(300) { source.append("same") }
            assertTrue(adapter.refresh(source::changesSince))
            assertEquals(299L, adapter.getItemId(299))
            assertFalse(adapter.refresh(source::changesSince))
            repeat(10) { source.append("same") }
            assertTrue(adapter.refresh(source::changesSince))
            assertEquals(10L, adapter.getItemId(0))
            assertEquals(299L, adapter.getItemId(289))
            assertEquals(309L, adapter.getItemId(299))
            source.clear()
            source.append("after clear")
            adapter.refresh(source::changesSince)
            assertEquals(310L, adapter.getItemId(0))
            assertEquals(listOf("+0/300", "-0/10", "+290/10", "-0/300", "+0/1"), events)
        }
    }

    @Test fun tailFollowsOnlyAtBottomAndKeepsReaderAnchorAcrossEviction() {
        InstrumentationRegistry.getInstrumentation().runOnMainSync {
            val context = ApplicationProvider.getApplicationContext<Context>()
            val source = RecentLogWindow(300)
            var reads = 0
            val view = PlayerLogView(context) { cursor -> reads++; source.changesSince(cursor) }
            val layout = view.layoutManager as LinearLayoutManager
            fun render() {
                view.refresh()
                // This harness owns the view without a window. Complete the
                // full traversal after scroll requests even at the same size.
                view.forceLayout()
                view.measure(View.MeasureSpec.makeMeasureSpec(640, View.MeasureSpec.EXACTLY),
                    View.MeasureSpec.makeMeasureSpec(500, View.MeasureSpec.EXACTLY))
                view.layout(0, 0, 640, 500)
            }
            repeat(300) { source.append("line $it") }
            repeat(362) { view.requestRefresh() }
            assertEquals(0, reads) // detached page
            render()
            assertEquals(299, layout.findLastVisibleItemPosition())
            layout.scrollToPositionWithOffset(120, -5)
            render()
            val anchor = checkNotNull(layout.findViewByPosition(120))
            val y = anchor.top
            repeat(15) { source.append("new $it") }
            render()
            val retained = checkNotNull(layout.findViewByPosition(105))
            assertEquals(120L, view.getChildViewHolder(retained).itemId)
            assertEquals(y, retained.top)
            assertTrue(view.canScrollVertically(1))
            view.scrollToPosition(299)
            render()
            source.append("end")
            render()
            assertEquals(299, layout.findLastVisibleItemPosition())
            assertFalse(view.canScrollVertically(1))
        }
    }
}
