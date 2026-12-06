# Working on fie

## Ask first

If anything is ambiguous or more than one viable option fits, stop and ask
the maintainer. This includes what to record as project knowledge. State
what needs deciding and, where there are options, explain their tradeoffs.
Wait for an explicit answer before proceeding. Ask again whenever a new
ambiguity or choice comes up, even after approval.

## Review one change at a time

Read the [project map and invariants](README.md) before proposing a change.

1. Before editing, show the maintainer one change: what will change, why,
   what it touches, and how to check it. Wait for explicit approval. An exact,
   unambiguous request counts as approval; a broad goal does not.
2. Implement and check only the approved change, including its tests and
   knowledge updates where needed. If the intended behavior or scope needs
   to change, explain why and get approval before proceeding.
3. Don't print the diff. Give the command that shows it using `delta`, including any new
   files, and explain what changed, what the check established, and what
   remains uncertain. Wait for the maintainer to accept it before starting
   the next change.

## Keep project knowledge current

Keep one home for each fact. Link behavior to code or tests; record intent
and rationale only when the maintainer confirms them. If the docs and code
disagree, show both during review rather than silently picking one.

Update facts in place and remove what no longer applies. Use Git for
history. Split out a topic only when it needs its own page, then link it
from the project map.
