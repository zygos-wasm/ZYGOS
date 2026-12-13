# RFCs

This directory holds the RFC (Request for Comments) documents for major
ZYGOS changes: new WebAssembly proposals, JIT architecture overhauls,
WASI Preview interfaces, ABI alterations, and similar project-wide
decisions.

## Process today (bootstrap)

ZYGOS is founder-led (see `GOVERNANCE.md`), so the RFC process runs at
bootstrap scale:

1. Copy `0000-template.md` to `NNNN-short-title.md`, where `NNNN` is the
   next free number, and fill in every section.
2. Open a pull request with the document. Discussion happens on the PR.
3. The project owner accepts, rejects, or asks for changes on the PR.
   Accepted RFCs are merged with status `Accepted`; implementation work
   may reference the RFC number in its issues and pull requests.

When a maintainer team and a Technical Steering Committee exist, this
process will be replaced by the full RFC process described in
`GOVERNANCE.md` (public discussion period and TSC approval).

## Index

| RFC  | Title                  | Status |
| ---- | ---------------------- | ------ |
| 0000 | Template (not an RFC)  | —      |
