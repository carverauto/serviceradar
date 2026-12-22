----------------------------- MODULE Episode -----------------------------
EXTENDS Naturals, FiniteSets
CONSTANT SharedKey
VARIABLES actual, expected, opening, first, seen
vars == <<actual, expected, opening, first, seen>>
Detectors == {"spike", "drift"}
Producers == {"a", "b"}
Key(d) == IF SharedKey THEN "spike" ELSE d
Init ==
  /\ actual = [d \in Detectors |-> {}]
  /\ expected = actual
  /\ opening = [d \in Detectors |-> "none"]
  /\ first = opening
  /\ seen = {}
Step(d,p,on) ==
  LET k == Key(d)
      Change(s) == IF on THEN s \cup {p} ELSE s \ {p}
  IN /\ actual' = [actual EXCEPT ![k] = Change(@)]
     /\ expected' = [expected EXCEPT ![d] = Change(@)]
     /\ opening' = IF on /\ actual[k] = {} THEN [opening EXCEPT ![k] = p] ELSE opening
     /\ first' = IF on /\ expected[d] = {} THEN [first EXCEPT ![d] = p] ELSE first
     /\ seen' = seen \cup {d}
Next == \E d \in Detectors, p \in Producers, on \in BOOLEAN : Step(d,p,on)
Spec == Init /\ [][Next]_vars
Independent == \A d \in Detectors : actual[Key(d)] = expected[d]
OpeningPreserved == \A d \in Detectors : opening[Key(d)] = first[d]
NoOverlap == ~(seen = Detectors /\ \A d \in Detectors : Cardinality(expected[d]) = 2)
=============================================================================
