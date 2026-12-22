package com.grafana.faro;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertNotEquals;
import static org.junit.Assert.assertTrue;

import org.junit.Test;

public class OutboxLeaseTest {
    private final OutboxLease lease = new OutboxLease();
    private final Object push = new Object();
    private final Object ui = new Object();

    @Test
    public void onlyOneEngineDeliversAtATime() {
        assertTrue(lease.claim(push).granted);
        assertFalse(lease.claim(ui).granted);

        lease.release(ui);
        assertFalse("only the holder can release", lease.claim(ui).granted);

        lease.release(push);
        assertTrue(lease.claim(ui).granted);
        assertFalse(lease.claim(push).granted);
    }

    @Test
    public void generationIsStableForASingleEngine() {
        assertEquals(1, lease.claim(ui).generation);
        assertEquals(1, lease.claim(ui).generation);
        lease.release(ui);
        assertEquals(1, lease.claim(ui).generation);
    }

    @Test
    public void aWaitingEngineChangesTheGenerationOfTheHolder() {
        int before = lease.claim(push).generation;
        lease.claim(ui);
        assertNotEquals(before, lease.claim(push).generation);
    }

    @Test
    public void aDestroyedEngineGivesUpTheLeaseAndItsBatches() {
        lease.claim(push);
        int before = lease.claim(ui).generation;
        lease.remove(push);

        OutboxLease.Claim claim = lease.claim(ui);
        assertTrue(claim.granted);
        assertNotEquals(before, claim.generation);
    }

    @Test
    public void anEngineDestroyedBeforeItsFirstClaimMayHaveSavedBatches() {
        int before = lease.claim(ui).generation;
        lease.remove(push);
        OutboxLease.Claim claim = lease.claim(ui);
        assertTrue(claim.granted);
        assertNotEquals(before, claim.generation);
    }
}
