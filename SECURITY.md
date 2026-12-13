# Security Policy & CVE Process

## Security Policy

We take the security of the **ZYGOS Runtime** very seriously. As an elite, high-performance WebAssembly virtual machine, sandboxing integrity is our highest priority. 

This document outlines our security policies, how to report vulnerabilities, and our process for CVE tracking.

## Supported Versions

ZYGOS is pre-1.0 and has no stable release yet. Security fixes are applied to the current development state.

| Version | Supported |
| ------- | --------- |
| main (pre-1.0 development) | ✅ Yes     |

## Reporting a Vulnerability

If you discover a security vulnerability in ZYGOS, please **do not report it via public GitHub issues**. Instead, follow our responsible disclosure process to protect users of the runtime:

1. **Private report**: Open a private vulnerability report through GitHub: [Report a vulnerability](https://github.com/zygos-wasm/ZYGOS/security/advisories/new). Include a detailed description of the vulnerability, a Proof of Concept (PoC) and instructions to reproduce.
2. **Response**: We will acknowledge your report as soon as we can, and work with you on validation and a fix before any public disclosure.

## Responsible Disclosure Process

Once a vulnerability is reported:
1. **Validation**: The ZYGOS maintainers will validate the vulnerability in a private security fork.
2. **Mitigation**: We will develop a security patch.
3. **Coordination**: We will coordinate the disclosure timing with the reporter before any public disclosure.
4. **Disclosure & CVE**: We will publish a Security Advisory, request a CVE identifier, and publish the fix on the `main` branch. ZYGOS has no stable release yet, so there is no patched release version to upgrade to: the fix lands on `main` and will be part of the first release published after it. The process will generally complete within **30 to 90 days** from the initial report.

## Sandboxing Guarantees

ZYGOS provides strict guarantees for its runtime sandbox:
- **Zero-Cost Bounds Checking**: Out-of-bounds accesses trigger OS/hardware traps (`SIGSEGV` or `VEH`) which are converted to safe, catchable execution errors (`error.MemoryOutOfBounds`) without crashing the host process.
- **WASI Path Virtualization**: All WASI file and directory accesses are strictly checked against pre-opened guest paths to prevent directory traversal attacks (`../` escapes).
- **Resource Constraints (DoS Mitigation)**: Memory allocation, execution CPU fuel/epoch limits, stack depth, and directory/socket handles are strictly capped to prevent Denial of Service (DoS) attacks on the host.
