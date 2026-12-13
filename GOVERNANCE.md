# ZYGOS Open Governance Charter

This document outlines the governance model for the **ZYGOS WebAssembly Runtime Project**. ZYGOS is committed to an open, consensus-based, transparent, and vendor-neutral governance model aligned with the standards of the **Bytecode Alliance** and the broader open-source ecosystem.

---

## 1. Principles

1. **Vendor Neutrality**: No single entity, corporation, or individual retains exclusive control over project direction or technical decisions.
2. **Open Consensus**: Major architectural changes, features, and specification implementations are discussed openly and decided through technical consensus.
3. **Meritocracy & Transparency**: Leadership and maintainership privileges are earned through sustained technical contributions, code reviews, and community engagement. All decisions are documented publicly.

---

## 2. Roles and Responsibilities

### Contributors
Anyone who interacts with the project via issues, pull requests, documentation, benchmarks, or community discussions.
* **Responsibilities**: Abide by the Project Code of Conduct and submit high-quality code and documentation.

### Reviewers
Sustained contributors who demonstrate technical competence and domain knowledge in specific areas of the ZYGOS runtime (e.g., Interpreter, JIT, AOT, WASI, Security, GC).
* **Privileges**: Granted review authority on Pull Requests.
* **Requirement**: Nominated by an existing Maintainer after at least 5 merged non-trivial contributions.

### Maintainers
Core contributors responsible for overall codebase quality, release engineering, security auditing, and merging Pull Requests.
* **Privileges**: Direct write and merge access to the repository, triage permissions, and vote on technical proposals.
* **Requirement**: Nominated by a 2/3 majority vote of current Maintainers based on consistent technical excellence and community governance participation.

### Technical Steering Committee (TSC)
The TSC is the governing body responsible for the overall technical vision, architecture RFC approvals, specification compliance roadmap, and foundation alignment.
* **Initial Structure**: During the bootstrap phase, leadership is held by the Project Founders. As the community grows, the TSC expands to elected Maintainer representatives.
* **Responsibilities**:
  - Approve architectural RFCs (Request for Comments).
  - Resolve technical deadlocks.
  - Represent the ZYGOS project in foundation alliances (e.g., Bytecode Alliance Technical Steering Committee).

---

## 3. Decision-Making Process

### Consensus Standard
The project strives for technical consensus. A proposal or Pull Request is considered approved when:
- It receives approval from at least **2 Maintainers**.
- No Maintainer or TSC member objects with a technical blocker within **72 hours**.

### RFC Process for Major Changes
Major features (e.g., new Wasm proposals, JIT architecture overhauls, WASI Preview interfaces, ABI alterations) require a formal **RFC** submitted under `rfcs/`.
1. **Draft Phase**: The author submits a PR with the RFC proposal document.
2. **Discussion Period**: Public review for a minimum of **7 calendar days**.
3. **Approval**: Unanimous or 2/3 majority vote of the TSC.

---

## 4. Code of Conduct & Safety

ZYGOS enforces a strict Code of Conduct to ensure an inclusive, welcoming environment. Violations may result in temporary or permanent suspension of contributor/maintainer privileges by decision of the TSC.

---

## 5. Transition to Foundation Hosting

Upon meeting theBytecode Alliance incubation requirements, ZYGOS agrees to transfer trademark rights and repository administration to the foundation while preserving this open governance charter for community-driven development.
