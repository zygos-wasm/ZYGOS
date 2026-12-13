# ZYGOS ABI Versioning Policy

## Version Scheme

ZYGOS follows [Semantic Versioning 2.0.0](https://semver.org/).

The current version is **0.1.0-dev** (Pre-Release / Initial Development Phase).

Under SemVer (Clause 4):
> "Major version zero (0.y.z) is for initial development. Anything MAY change at any time.
> The public API SHOULD NOT be considered stable until 1.0.0 is released."

### Macro Reference

```c
#define ZYGOS_VERSION_MAJOR 0
#define ZYGOS_VERSION_MINOR 1
#define ZYGOS_VERSION_PATCH 0

// Packed integer: major*1000000 + minor*1000 + patch
#define ZYGOS_VERSION ZYGOS_MAKE_VERSION(0, 1, 0)
```

### Runtime Check

Every integration point can verify the version at startup:

```c
#include "zygos.h"
#include <assert.h>

void zygos_check_compat(void) {
    uint32_t ver = zygos_version();
    assert(ver == ZYGOS_VERSION && "ZYGOS header and library version mismatch");
}
```

## Transition to Stable 1.0.0 (GA Release Roadmap)

1. **0.1.0-dev (Current):** Full feature integration, architectural validation, W3C spec conformance harness.
2. **0.2.0-beta:** Public developer preview with binary distributions, C ABI stability freeze.
3. **1.0.0-rc1:** Release candidate for enterprise stress testing and external audits.
4. **1.0.0 (GA):** Official General Availability release with guaranteed backwards binary compatibility.
