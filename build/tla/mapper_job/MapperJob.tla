--------------------------- MODULE MapperJob ---------------------------
EXTENDS Naturals
CONSTANT Bug
VARIABLE j
vars == <<j>>

Init == j = [queued |-> TRUE, phase |-> "pending", claimed |-> 0,
             canceled |-> FALSE, failed |-> FALSE, rounds |-> 0,
             writer |-> FALSE, published |-> FALSE]

Cancel ==
    /\ j.phase \in {"pending", "running"}
    /\ j' = [j EXCEPT !.canceled = TRUE, !.phase = "canceled",
                      !.published = (j.phase = "pending" \/ Bug = "early")]

Pickup ==
    /\ j.queued
    /\ IF j.phase = "pending" \/ Bug = "restart"
       THEN j' = [j EXCEPT !.queued = FALSE, !.claimed = @ + 1, !.phase = "running"]
       ELSE j' = [j EXCEPT !.queued = FALSE]

BeginRound ==
    /\ j.phase = "running" /\ ~j.writer /\ j.rounds < 2
    /\ j' = [j EXCEPT !.writer = TRUE]

Drain ==
    /\ j.writer
    /\ j' = [j EXCEPT !.writer = FALSE, !.rounds = @ + 1]

Fail ==
    /\ j.phase = "running" /\ ~j.writer
    /\ j' = [j EXCEPT !.failed = TRUE, !.phase = "failed"]

Publish ==
    /\ ~j.published /\ ~j.writer
    /\ j.phase \in {"failed", "canceled"} \/ (j.phase = "running" /\ j.rounds = 2)
    /\ j' = [j EXCEPT !.published = TRUE,
                      !.phase = IF @ = "running" \/ (j.failed /\ Bug = "success")
                                THEN "completed" ELSE @]

Next == Pickup \/ Cancel \/ BeginRound \/ Drain \/ Fail \/ Publish
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

CanceledStaysCanceled == j.canceled => j.phase = "canceled"
FailedStaysFailed == j.failed => j.phase = "failed"
SingleClaim == j.claimed <= 1
DrainedBeforePublish == j.published => ~j.writer
SuccessAfterRounds == j.phase = "completed" => j.rounds = 2
EventuallyPublished == <>j.published
NeverCompleted == ~(j.published /\ j.phase = "completed")
NeverCanceledDuringRound == ~(j.canceled /\ j.writer)
=============================================================================
