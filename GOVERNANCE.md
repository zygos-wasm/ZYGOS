# ZYGOS Governance

This document describes how the **ZYGOS WebAssembly Runtime Project** is
governed today, and the governance model the project intends to adopt as
its community grows.

---

## 1. Governance Today: Founder-Led Bootstrap

ZYGOS is currently a founder-led project in its bootstrap phase. The
`zygos-wasm` GitHub organization has a single member — the founder and
project owner, [@gamesapeca](https://github.com/gamesapeca) — who today:

- reviews and merges every pull request (see `CODEOWNERS`);
- makes all technical and project decisions;
- triages issues and security reports;
- enforces the Code of Conduct.

There is no maintainer team, no Technical Steering Committee, and no
formal vote on proposals at this stage. Anyone is welcome to contribute
code, documentation, benchmarks, and discussion; contributions are
reviewed and merged by the project owner.

The rest of this charter describes the **intended** governance model. It
is a statement of direction, not a description of current practice: each
part of it takes effect only when the corresponding body actually
exists.

---

## 2. Intended Model

### Principles

1. **Vendor Neutrality**: No single entity, corporation, or individual
   retains exclusive control over project direction or technical
   decisions.
2. **Open Consensus**: Major architectural changes, features, and
   specification implementations are discussed openly and decided
   through technical consensus.
3. **Meritocracy & Transparency**: Leadership and maintainership
   privileges are earned through sustained technical contributions,
   code reviews, and community engagement. All decisions are documented
   publicly.

### Roles (intended)

- **Contributors**: Anyone who interacts with the project via issues,
  pull requests, documentation, benchmarks, or community discussions.
  Contributors are expected to abide by the Project Code of Conduct and
  to submit high-quality code and documentation.
- **Reviewers**: Sustained contributors with review authority on pull
  requests in specific areas of the runtime (e.g., Interpreter, JIT,
  AOT, WASI, Security, GC), nominated by a Maintainer after at least 5
  merged non-trivial contributions.
- **Maintainers**: Core contributors responsible for overall codebase
  quality, release engineering, security auditing, and merging pull
  requests, nominated by a 2/3 majority vote of current Maintainers.
- **Technical Steering Committee (TSC)**: The governing body for the
  overall technical vision, architecture RFC approvals, the
  specification compliance roadmap, and foundation alignment, formed
  from elected Maintainer representatives once a maintainer team exists.

### Decision-making (intended)

The project will strive for technical consensus. Under the intended
model, a proposal or pull request is considered approved when:

- it receives approval from at least **2 Maintainers**; and
- no Maintainer or TSC member objects with a technical blocker within
  **72 hours**.

### RFC process (intended)

Major features (e.g., new Wasm proposals, JIT architecture overhauls,
WASI Preview interfaces, ABI alterations) will require a formal **RFC**
submitted under `rfcs/`, with a draft phase, a public discussion period
of at least **7 calendar days**, and approval by the TSC (unanimous or
2/3 majority). While the project is founder-led, the bootstrap version
of this process in [`rfcs/README.md`](rfcs/README.md) applies instead:
the project owner decides.

---

## 3. Code of Conduct & Safety

ZYGOS enforces its Code of Conduct to ensure an inclusive, welcoming
environment. Today, enforcement is the project owner's responsibility
(see `CODE_OF_CONDUCT.md`); under the intended model, violations may
result in temporary or permanent suspension of contributor or maintainer
privileges by decision of the TSC.

---

## 4. Foundation Hosting (Aspiration)

If ZYGOS grows to meet the Bytecode Alliance incubation requirements,
the project intends to evaluate transferring trademark rights and
repository administration to the foundation while preserving this
governance charter for community-driven development.
