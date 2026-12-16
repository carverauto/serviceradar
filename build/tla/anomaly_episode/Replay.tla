----------------------------- MODULE Replay -----------------------------
EXTENDS Naturals, FiniteSets, Sequences
CONSTANT Guard
\* One producer, one detector. Messages are in sample-time order at the
\* source, but may be delayed, duplicated, or replayed from a checkpoint.
Reports == <<"open", "open", "cleared", "open">>
VARIABLES sent, pending, checkpoint, latest, state, timeout
vars == <<sent, pending, checkpoint, latest, state, timeout>>
Init ==
  /\ sent = 0 /\ pending = {} /\ checkpoint = {}
  /\ latest = 0 /\ state = "absent" /\ timeout = 0
Send ==
  /\ sent < Len(Reports)
  /\ sent' = sent + 1 /\ pending' = pending \cup {sent + 1}
  /\ UNCHANGED <<checkpoint, latest, state, timeout>>
Save ==
  /\ checkpoint' = pending
  /\ UNCHANGED <<sent, pending, latest, state, timeout>>
Restart ==
  /\ pending' = pending \cup checkpoint
  /\ UNCHANGED <<sent, checkpoint, latest, state, timeout>>
Deliver(i) ==
  /\ pending' = pending \ {i}
  /\ UNCHANGED <<sent, checkpoint, timeout>>
  /\ IF (latest = 0 /\ Reports[i] = "cleared") \/ (Guard /\ i <= latest)
     THEN UNCHANGED <<latest, state>>
     ELSE /\ latest' = IF i > latest THEN i ELSE latest
          /\ state' = Reports[i]
Sweep ==
  /\ state = "open"
  /\ state' = "timed_out" /\ timeout' = latest
  /\ UNCHANGED <<sent, pending, checkpoint, latest>>
Next == Send \/ Save \/ Restart \/ Sweep \/ (\E i \in pending : Deliver(i))
Spec == Init /\ [][Next]_vars
LatestWins ==
  IF latest = 0 THEN state = "absent"
  ELSE IF latest = timeout THEN state = "timed_out"
  ELSE state = Reports[latest]
=============================================================================
