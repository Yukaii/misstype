# Protected beam trial · 2026-12-14

Hypothesis. The next word can identify a prematurely discarded reading
in a mostly untoned run. Protecting one or two such prefixes in the
existing width of 16 should recover at least seven clean references at
strict @16, two clean first choices and thirteen neighbor first choices
on the 640-document frozen validation split. A single slip means a bare
neighbor for the primary threshold. Report all five edits separately.

Use the shipped model as a lookahead scorer without fitting anything.
Compare one and two slots, weak and strong right context and conservative
versus lower promotion thresholds. Rank validation trials by number of
primary thresholds met, then total net hits across the three endpoints,
then fewer slots. Lock one trial even if unsuccessful, measure it once
on the requested v1 test for diagnosis and stop development on failure.
The v1 documents have been reported before. They cannot supply a new
blind estimate. Historical suites check regressions only.

Require unchanged mixed and Latin handling, no additional false switches
or newly unreachable typo, no regression on toned, partial, wrong-key
or typing effort, no higher peak or p95 and no additional model bytes.
Measure both arms offline with identical resources and interleaved
fresh processes. Retain a replayable patch only if rejected.
