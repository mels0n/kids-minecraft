# docs

Diátaxis layout. Create a directory together with its first document, never as an empty
placeholder. Today `how-to/` and `adr/` exist; the others are listed for when they are needed.

- `tutorials/` - Learning-oriented. A guided path for someone new, guaranteed to work start to finish.
- `how-to/` - Task-oriented. "How do I deploy the server." Assumes competence, solves one problem.
- `reference/` - Information-oriented, and GENERATED. Never hand-write here: hand-maintained reference drifts and is discovered only when someone trusts it. Reference never explains.
- `explanation/` - Understanding-oriented. Why the system is shaped this way, trade-offs, context. Links to reference, never duplicates it.
- `adr/` - Numbered architecture decision records. Immutable once accepted; superseded rather than edited. Use TEMPLATE.md.
