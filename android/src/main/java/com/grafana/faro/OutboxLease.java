package com.grafana.faro;

import androidx.annotation.NonNull;
import androidx.annotation.Nullable;

import java.util.HashSet;
import java.util.Set;

/**
 * Lets one Flutter engine at a time deliver the offline batches that all engines in the process
 * save to the same folder. Dart isolates of different engines share no memory, so the lease has
 * to live here.
 */
final class OutboxLease {
    /** The outcome of a claim. */
    static final class Claim {
        final boolean granted;
        /** Changes when another engine may have changed the saved batches. */
        final int generation;

        Claim(boolean granted, int generation) {
            this.granted = granted;
            this.generation = generation;
        }
    }

    private final Set<Object> engines = new HashSet<>();
    private @Nullable Object holder;
    private @Nullable Object lastClaimant;
    private int generation = 0;

    /** Claims the lease for {@code engine}. An engine that already holds it keeps it. */
    synchronized Claim claim(@NonNull Object engine) {
        engines.add(engine);
        // A denied claim counts too: that engine has saved batches the holder has not seen.
        if (lastClaimant != engine) {
            lastClaimant = engine;
            generation++;
        }
        if (holder == null) {
            holder = engine;
        }
        return new Claim(holder == engine, generation);
    }

    /** Ends a delivery pass. Does nothing when {@code engine} does not hold the lease. */
    synchronized void release(@NonNull Object engine) {
        if (holder == engine) {
            holder = null;
        }
    }

    /** Forgets a destroyed engine, so the remaining engines take over what it saved. */
    synchronized void remove(@NonNull Object engine) {
        release(engine);
        if (engines.remove(engine)) {
            generation++;
        }
        if (lastClaimant == engine) {
            lastClaimant = null;
        }
    }
}
