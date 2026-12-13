import com.zygos.ZygosRuntime;

/**
 * End-to-end smoke test for the ZYGOS Java JNI bridge.
 *
 * Loads a minimal WebAssembly module exporting add(i32, i32) -> i32,
 * invokes it through the bridge and checks the result. The process
 * exits with a non-zero status on any divergence, and fails to start
 * at all (UnsatisfiedLinkError) when the native bridge is missing.
 */
public class ZygosRuntimeSmokeTest {
    // (module
    //   (func (export "add") (param i32 i32) (result i32)
    //     local.get 0
    //     local.get 1
    //     i32.add))
    private static final byte[] ADD_MODULE = {
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f,
        0x03, 0x02, 0x01, 0x00,
        0x07, 0x07, 0x01, 0x03, 0x61, 0x64, 0x64, 0x00, 0x00,
        0x0a, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a, 0x0b
    };

    public static void main(String[] args) {
        int result;
        try (ZygosRuntime runtime = new ZygosRuntime();
             ZygosRuntime.Instance instance = runtime.instantiate(ADD_MODULE)) {
            result = instance.invokeI32("add", 40, 2);
        }
        if (result != 42) {
            System.err.println("ZYGOS_JNI_SMOKE_FAIL expected 42 but got " + result);
            System.exit(1);
        }
        System.out.println("ZYGOS_JNI_SMOKE_OK add(40, 2) = " + result);
    }
}
