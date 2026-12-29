package com.grafana.faro

import java.util.concurrent.CyclicBarrier
import kotlin.concurrent.thread
import org.junit.Assert.assertEquals
import org.junit.Test

class OutboxLeaseThreadSafetyTest {
    @Test
    fun everyEngineRemovalChangesTheGenerationWhenThreadsOverlap() {
        val lease = OutboxLease()
        val observer = Any()
        val before = lease.claim(observer).generation
        val start = CyclicBarrier(THREADS)

        val threads = List(THREADS) {
            thread {
                val engine = Any()
                start.await()
                repeat(REMOVALS_PER_THREAD) { lease.remove(engine) }
            }
        }
        threads.forEach { it.join() }

        val after = lease.claim(observer).generation
        assertEquals(THREADS * REMOVALS_PER_THREAD, after - before)
    }

    private companion object {
        const val THREADS = 8
        const val REMOVALS_PER_THREAD = 10_000
    }
}
