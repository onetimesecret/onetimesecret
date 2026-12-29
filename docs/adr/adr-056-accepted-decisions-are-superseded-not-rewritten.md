---
id: "056"
status: accepted
title: "ADR-056: Accepted decisions are superseded, not rewritten"
---

## Status

Accepted. Supersedes parts of
[ADR-036](adr-036-johnny5-is-alive.md). See
[What this supersedes](#what-this-supersedes).

## Date

2026-12-29

## Context

Two rules for a decision that changes were in force at the same time. The
[ADR guide](README.md#preserve-accepted-decisions) says not to rewrite an
accepted decision, and to write a new record instead. ADR-036 says to edit the
record in place, and that there is no superseded status.

The guide had its rule first and kept it when it was rewritten in September
2026. Practice after ADR-036 followed neither rule all the time. ADR-053
superseded ADR-012. ADR-054 lists what it supersedes. ADR-044 and ADR-050 had
their decisions edited, with a dated "Amended" line that both rules exclude.

A contributor could follow one rule and break the other, so a review could
object to either choice.

## Decision

### A changed decision gets a new record {#a-changed-decision-gets-a-new-record}

After acceptance, the decision and its rationale stay as they were written. A
change to the decision is a new ADR. Clarifications and execution details go in
dated Implementation Notes in the existing record.

The reason a decision was made is most useful when someone wants to change it.
A new record puts the old reason and the new one side by side, in files that a
reader finds without searching git history.

### The earlier record points forward {#the-earlier-record-points-forward}

- When a new ADR replaces the whole decision, the earlier record gets the status
  `superseded` and a link to the new one.
- When it replaces only a part, the earlier record stays `accepted` and gets a
  dated Implementation Note that names the part and links to the new one. The
  new record lists the parts it replaces.

### References and anchors stay, with one change {#references-and-anchors-stay}

ADR numbers are permanent, anchors are declared, code comments cite and do not
restate, and `bin/lint adr` checks that references resolve. Those rules do not
depend on editing in place.

One rule changes. ADR-036 says that a section moved to another record leaves its
anchor with a single line of body. In an accepted record, that would remove the
decision and its reasons while the anchor still passes the lint check. So when an
accepted section moves, its anchor and its text both stay, and a dated
Implementation Note links to the new place. The anchor stays there also when no
reference to it remains.

## What this supersedes

In ADR-036:

- `documents-are-edited-in-place`: all of it.
- `moving-leaves-a-forwarding-anchor`: the single line of body and the later
  deletion, for accepted decisions and their rationale. A proposed record can
  still be edited.
- `status-values`: the statuses are those in the guide, `superseded` and
  `deprecated` included. `retired` is not used.
- `frontmatter-metadata`: records have `Status` and `Date` sections, as the
  template and the guide ask.
- `git-carries-history`: git no longer has to replace the chain of records.
- The Rollout section: nothing is left to convert.

## Trade-offs

- **We lose**: one document that always gives the current decision. A reader who
  opens an earlier record must follow its link.
- **We gain**: each decision stays readable with the reasons it had at the time,
  and a review sees a change of decision as a new record.
- **Risk**: a new record without a pointer in the earlier one leaves the earlier
  one looking current. `bin/lint adr` does not check for that pointer.

## Implementation Notes

### Records that were already edited (2026-12-29)

Records whose decision was edited before this date stay as they are, ADR-044 and
ADR-050 included. The rule applies to changes from now on.

## Related

- [ADR guide](README.md)
- [ADR-036: ADRs Are Living Documents; Git Is the History](adr-036-johnny5-is-alive.md)
