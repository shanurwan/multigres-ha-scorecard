# A postmaster crash and failover that the Shard status does not show

Build `f61f1370`, drill `primary-postgres-crash`: SIGKILL to the primary's postmaster, with the pod, its containers and the node left running.

What the writer saw: the primary moved from zone z3 to z1, inserts stopped for 6.2 s, and none of the 14,193 acknowledged inserts were lost. WAL archiving worked on the new primary (the segment after a forced switch was archived in 0.8 s).

What the cluster reported: the Shard was `Healthy` with all three pooler pods Ready in every one of the 126 samples taken once a second from the fault until the end of the run ([shard.log](../results/runs/20261205T111540Z_f61f1370/primary-postgres-crash-1/shard.log)). The failover is visible in multiorch's logs, not in the Shard status or pod readiness.

So the scorecard records `time_to_healthy_s` = 0 for this drill. That number means the status never changed, not that nothing happened. Anyone alerting on the Shard phase or pod readiness alone would not see this event; the write gap and the primary's zone are the signals that show it.

One run so far. The nightly repeats will show whether the status ever catches a postmaster crash.
