# Security Policy & CVE Process

## Security Policy

We take the security of the **ZYGOS Runtime** very seriously. As an elite, high-performance WebAssembly virtual machine, sandboxing integrity is our highest priority. 

This document outlines our security policies, how to report vulnerabilities, and our process for CVE tracking.

## Supported Versions

Only the latest stable release and major active development releases receive security updates.

| Version | Supported |
| ------- | --------- |
| v1.0.x  | ✅ Yes     |
| < v1.0  | ❌ No      |

## Reporting a Vulnerability

If you discover a security vulnerability in ZYGOS, please **do not report it via public GitHub issues**. Instead, follow our responsible disclosure process to protect users of the runtime:

1. **Email Reports**: Send a detailed description of the vulnerability, including a Proof of Concept (PoC) and instructions to reproduce, to **security@zygos.org**.
2. **PGP Encryption**: If desired, you can request our PGP public key to encrypt the report.
3. **Response Time**: We will acknowledge receipt of your report within **24 hours** and provide a status update and remediation plan within **3 business days**.

## Responsible Disclosure Process

Once a vulnerability is reported:
1. **Validation**: The ZYGOS maintainers will validate the vulnerability in a private security fork.
2. **Mitigation**: We will develop a security patch.
3. **Coordination**: We will coordinate with affected parties/integrators (e.g. the Nub plugin system) to ensure they can apply the update before public disclosure.
4. **Disclosure & CVE**: We will publish a Security Advisory, request a CVE identifier, publish the fix, and release a new patched version. The process will generally complete within **30 to 90 days** from the initial report.

## Sandboxing Guarantees

ZYGOS provides strict guarantees for its runtime sandbox:
- **Zero-Cost Bounds Checking**: Out-of-bounds accesses trigger OS/hardware traps (`SIGSEGV` or `VEH`) which are converted to safe, catchable execution errors (`error.MemoryOutOfBounds`) without crashing the host process.
- **WASI Path Virtualization**: All WASI file and directory accesses are strictly checked against pre-opened guest paths to prevent directory traversal attacks (`../` escapes).
- **Resource Constraints (DoS Mitigation)**: Memory allocation, execution CPU fuel/epoch limits, stack depth, and directory/socket handles are strictly capped to prevent Denial of Service (DoS) attacks on the host.
