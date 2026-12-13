using System;
using System.Text;
using Xunit;
using Zygos.NET;

namespace Zygos.NET.Tests
{
    public class ZygosSdkTests
    {
        // WASM binary module exporting add(i32, i32) -> i32
        private static readonly byte[] AddWasmBytes = new byte[]
        {
            0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // Magic + Version
            0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f, // Type section: (i32, i32) -> i32
            0x03, 0x02, 0x01, 0x00, // Function section
            0x07, 0x07, 0x01, 0x03, 0x61, 0x64, 0x64, 0x00, 0x00, // Export "add"
            0x0a, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a, 0x0b // local.get 0, local.get 1, i32.add, end
        };

        // WASM binary module importing host.tick(i32) -> i32 and exporting run(i32) -> i32
        private static readonly byte[] ImportWasmBytes = new byte[]
        {
            0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
            0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f,
            0x02, 0x0d, 0x01, 0x04, 0x68, 0x6f, 0x73, 0x74, 0x04, 0x74, 0x69, 0x63, 0x6b, 0x00, 0x00,
            0x03, 0x02, 0x01, 0x00,
            0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x01,
            0x0a, 0x08, 0x01, 0x06, 0x00, 0x20, 0x00, 0x10, 0x00, 0x0b
        };

        // WASM binary module exporting 1-page memory and store(i32, i32) -> ()
        private static readonly byte[] MemWasmBytes = new byte[]
        {
            0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
            0x01, 0x06, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x00,
            0x03, 0x02, 0x01, 0x00,
            0x05, 0x03, 0x01, 0x00, 0x01,
            0x07, 0x12, 0x02,
                0x06, 0x6d, 0x65, 0x6d, 0x6f, 0x72, 0x79, 0x02, 0x00,
                0x05, 0x73, 0x74, 0x6f, 0x72, 0x65, 0x00, 0x00,
            0x0a, 0x0b, 0x01, 0x09, 0x00,
                0x20, 0x00, 0x20, 0x01, 0x36, 0x02, 0x00, 0x0b
        };

        [Fact]
        public void TestVersionQuery()
        {
            uint version = ZygosStore.Version;
            Assert.True(version >= 1000, $"Expected version >= 1000, got {version}");
        }

        [Fact]
        public void TestModuleDecodeAndInvocation()
        {
            using var store = new ZygosStore();
            using var module = ZygosModule.FromBytes(AddWasmBytes);
            using var instance = new ZygosInstance(store, module);

            var results = instance.Invoke("add", ZygosValue.FromI32(15), ZygosValue.FromI32(27));
            Assert.Single(results);
            Assert.Equal(ZygosValKind.I32, results[0].Kind);
            Assert.Equal(42, results[0].I32);
        }

        [Fact]
        public void TestHostFunctionLinkAndCallback()
        {
            using var store = new ZygosStore();
            using var linker = new ZygosLinker();

            linker.DefineFunction(
                store,
                "host",
                "tick",
                new byte[] { (byte)ZygosValKind.I32 },
                new byte[] { (byte)ZygosValKind.I32 },
                (args, results) =>
                {
                    results[0] = ZygosValue.FromI32(args[0].I32 + 42);
                });

            using var module = ZygosModule.FromBytes(ImportWasmBytes);
            using var instance = new ZygosInstance(store, module, linker);

            var results = instance.Invoke("run", ZygosValue.FromI32(8));
            Assert.Single(results);
            Assert.Equal(50, results[0].I32);
        }

        [Fact]
        public void TestZeroCopyMemorySpan()
        {
            using var store = new ZygosStore();
            using var module = ZygosModule.FromBytes(MemWasmBytes);
            using var instance = new ZygosInstance(store, module);

            Span<byte> mem = instance.GetMemorySpan();
            Assert.Equal(65536, mem.Length);

            _ = instance.Invoke("store", ZygosValue.FromI32(0), ZygosValue.FromI32(unchecked((int)0xDEADBEEF)));

            int val = BitConverter.ToInt32(mem.Slice(0, 4));
            Assert.Equal(unchecked((int)0xDEADBEEF), val);
        }
    }
}
