// ZYGOS Enterprise High-Performance .NET / C# SDK Bindings
// Zero-allocation FFI wrapper for Microsoft Azure / .NET 8+ Serverless Runtimes
// (C) 2026 ZYGOS Contributors - MIT License

using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;

namespace Zygos.NET
{
    public enum ZygosValKind : uint
    {
        I32 = 0,
        I64 = 1,
        F32 = 2,
        F64 = 3,
        ExternRef = 4,
        FuncRef = 5
    }

    [StructLayout(LayoutKind.Explicit, Size = 16)]
    public struct ZygosValue
    {
        [FieldOffset(0)] public ZygosValKind Kind;
        [FieldOffset(8)] public int I32;
        [FieldOffset(8)] public long I64;
        [FieldOffset(8)] public float F32;
        [FieldOffset(8)] public double F64;
        [FieldOffset(8)] public IntPtr Ref;

        public static ZygosValue FromI32(int val) => new() { Kind = ZygosValKind.I32, I32 = val };
        public static ZygosValue FromI64(long val) => new() { Kind = ZygosValKind.I64, I64 = val };
        public static ZygosValue FromF32(float val) => new() { Kind = ZygosValKind.F32, F32 = val };
        public static ZygosValue FromF64(double val) => new() { Kind = ZygosValKind.F64, F64 = val };
        public static ZygosValue FromRef(IntPtr ptr) => new() { Kind = ZygosValKind.ExternRef, Ref = ptr };

        public override string ToString()
        {
            return Kind switch
            {
                ZygosValKind.I32 => $"i32({I32})",
                ZygosValKind.I64 => $"i64({I64})",
                ZygosValKind.F32 => $"f32({F32})",
                ZygosValKind.F64 => $"f64({F64})",
                ZygosValKind.ExternRef => $"externref(0x{Ref:X})",
                ZygosValKind.FuncRef => $"funcref(0x{Ref:X})",
                _ => "unknown"
            };
        }
    }

    public static class ZygosNative
    {
        private const string LibName = "zygos";

        [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
        public delegate void ZygosHostFn(IntPtr store, IntPtr args, IntPtr results);

        [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
        public static extern uint zygos_version();

        [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
        public static extern IntPtr zygos_store_init();

        [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
        public static extern void zygos_store_deinit(IntPtr store);

        [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
        public static extern IntPtr zygos_linker_init();

        [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
        public static extern void zygos_linker_deinit(IntPtr linker);

        [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
        public static extern int zygos_module_decode(
            [In] byte[] bytes,
            UIntPtr size,
            out IntPtr outModule);

        [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
        public static extern void zygos_module_deinit(IntPtr module);

        [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
        public static extern int zygos_instantiate(
            IntPtr store,
            IntPtr module,
            IntPtr linker,
            out IntPtr outInstance);

        [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
        public static extern void zygos_instance_deinit(IntPtr instance);

        [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
        public static extern int zygos_invoke(
            IntPtr store,
            IntPtr instance,
            uint funcIdx,
            [In] ZygosValue[] args,
            uint argsLen,
            [Out] ZygosValue[] results,
            uint resultsLen,
            out UIntPtr outLen);

        [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
        public static extern int zygos_invoke_by_name(
            IntPtr store,
            IntPtr instance,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string name,
            [In] ZygosValue[] args,
            uint argsLen,
            [Out] ZygosValue[] results,
            uint resultsLen,
            out UIntPtr outLen);

        [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
        public static extern int zygos_linker_define_func(
            IntPtr store,
            IntPtr linker,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string moduleName,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string name,
            [In] byte[] paramTypes,
            uint paramsLen,
            [In] byte[] resultTypes,
            uint resultsLen,
            ZygosHostFn func);

        [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
        public static extern IntPtr zygos_instance_get_memory(
            IntPtr store,
            IntPtr instance,
            out UIntPtr outSize);

        [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
        public static extern int zygos_guest_alloc(
            IntPtr store,
            IntPtr instance,
            UIntPtr size,
            out int outOffset);

        [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
        public static extern int zygos_guest_free(
            IntPtr store,
            IntPtr instance,
            int offset,
            UIntPtr size);

        [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
        public static extern int zygos_guest_copy_string(
            IntPtr store,
            IntPtr instance,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string str,
            out int outOffset);

        [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
        public static extern int zygos_guest_copy_buffer(
            IntPtr store,
            IntPtr instance,
            [In] byte[] data,
            UIntPtr size,
            out int outOffset);

        [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
        public static extern void zygos_set_host_exception(
            IntPtr store,
            [MarshalAs(UnmanagedType.LPUTF8Str)] string message);

        [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
        public static extern IntPtr zygos_get_host_exception(
            IntPtr store,
            out UIntPtr outLen);

        [DllImport(LibName, CallingConvention = CallingConvention.Cdecl)]
        public static extern void zygos_clear_host_exception(IntPtr store);
    }

    public sealed class ZygosStore : IDisposable
    {
        internal IntPtr Handle { get; private set; }
        private readonly List<Delegate> _pinnedDelegates = new();
        private bool _disposed;

        public ZygosStore()
        {
            Handle = ZygosNative.zygos_store_init();
            if (Handle == IntPtr.Zero)
                throw new InvalidOperationException("Failed to initialize ZYGOS Store.");
        }

        public static uint Version => ZygosNative.zygos_version();

        internal void RegisterPinnedDelegate(Delegate callback)
        {
            ThrowIfDisposed();
            _pinnedDelegates.Add(callback);
        }

        public void SetHostException(string message)
        {
            ThrowIfDisposed();
            ArgumentNullException.ThrowIfNull(message);
            ZygosNative.zygos_set_host_exception(Handle, message);
        }

        public string? GetHostException()
        {
            ThrowIfDisposed();
            IntPtr ptr = ZygosNative.zygos_get_host_exception(Handle, out UIntPtr len);
            ulong byteLen = len.ToUInt64();
            if (ptr == IntPtr.Zero || byteLen == 0)
                return null;
            if (byteLen > int.MaxValue)
                throw new OverflowException("Host exception message exceeds Int32.MaxValue bytes.");
            return Marshal.PtrToStringUTF8(ptr, (int)byteLen);
        }

        public void ClearHostException()
        {
            ThrowIfDisposed();
            ZygosNative.zygos_clear_host_exception(Handle);
        }

        internal void ThrowIfDisposed()
        {
            if (_disposed || Handle == IntPtr.Zero)
                throw new ObjectDisposedException(nameof(ZygosStore));
        }

        public void Dispose()
        {
            if (!_disposed)
            {
                if (Handle != IntPtr.Zero)
                {
                    ZygosNative.zygos_store_deinit(Handle);
                    Handle = IntPtr.Zero;
                }
                _pinnedDelegates.Clear();
                _disposed = true;
            }
        }
    }

    public sealed class ZygosLinker : IDisposable
    {
        internal IntPtr Handle { get; private set; }
        private bool _disposed;

        public ZygosLinker()
        {
            Handle = ZygosNative.zygos_linker_init();
            if (Handle == IntPtr.Zero)
                throw new InvalidOperationException("Failed to initialize ZYGOS Linker.");
        }

        public void DefineFunction(
            ZygosStore store,
            string moduleName,
            string functionName,
            byte[] paramTypes,
            byte[] resultTypes,
            Action<ZygosValue[], ZygosValue[]> callback)
        {
            ThrowIfDisposed();
            ArgumentNullException.ThrowIfNull(store);
            store.ThrowIfDisposed();
            ArgumentNullException.ThrowIfNull(moduleName);
            ArgumentNullException.ThrowIfNull(functionName);
            ArgumentNullException.ThrowIfNull(paramTypes);
            ArgumentNullException.ThrowIfNull(resultTypes);
            ArgumentNullException.ThrowIfNull(callback);

            int paramCount = paramTypes.Length;
            int resultCount = resultTypes.Length;
            int valueSize = Marshal.SizeOf<ZygosValue>();

            ZygosNative.ZygosHostFn nativeCb = (sPtr, argsPtr, resPtr) =>
            {
                try
                {
                    var args = new ZygosValue[paramCount];
                    for (int i = 0; i < paramCount; i++)
                    {
                        IntPtr elemPtr = IntPtr.Add(argsPtr, i * valueSize);
                        args[i] = Marshal.PtrToStructure<ZygosValue>(elemPtr);
                    }

                    var results = new ZygosValue[resultCount];
                    callback(args, results);

                    for (int i = 0; i < resultCount; i++)
                    {
                        IntPtr elemPtr = IntPtr.Add(resPtr, i * valueSize);
                        Marshal.StructureToPtr(results[i], elemPtr, false);
                    }
                }
                catch (Exception ex)
                {
                    ZygosNative.zygos_set_host_exception(sPtr, ex.Message);
                }
            };

            store.RegisterPinnedDelegate(nativeCb);

            int rc = ZygosNative.zygos_linker_define_func(
                store.Handle,
                Handle,
                moduleName,
                functionName,
                paramTypes,
                (uint)paramCount,
                resultTypes,
                (uint)resultCount,
                nativeCb);

            if (rc != 0)
                throw new InvalidOperationException($"Failed to define host function '{moduleName}.{functionName}', error code: {rc}");
        }

        internal void ThrowIfDisposed()
        {
            if (_disposed || Handle == IntPtr.Zero)
                throw new ObjectDisposedException(nameof(ZygosLinker));
        }

        public void Dispose()
        {
            if (!_disposed)
            {
                if (Handle != IntPtr.Zero)
                {
                    ZygosNative.zygos_linker_deinit(Handle);
                    Handle = IntPtr.Zero;
                }
                _disposed = true;
            }
        }
    }

    public sealed class ZygosModule : IDisposable
    {
        internal IntPtr Handle { get; private set; }
        private bool _disposed;

        private ZygosModule(IntPtr handle)
        {
            Handle = handle;
        }

        public static ZygosModule FromBytes(byte[] wasmBytes)
        {
            ArgumentNullException.ThrowIfNull(wasmBytes);
            int rc = ZygosNative.zygos_module_decode(wasmBytes, (UIntPtr)wasmBytes.Length, out IntPtr handle);
            if (rc != 0 || handle == IntPtr.Zero)
                throw new InvalidOperationException($"Failed to decode and validate WASM module, error code: {rc}");
            return new ZygosModule(handle);
        }

        public static ZygosModule FromFile(string filePath)
        {
            ArgumentNullException.ThrowIfNull(filePath);
            byte[] bytes = File.ReadAllBytes(filePath);
            return FromBytes(bytes);
        }

        internal void ThrowIfDisposed()
        {
            if (_disposed || Handle == IntPtr.Zero)
                throw new ObjectDisposedException(nameof(ZygosModule));
        }

        public void Dispose()
        {
            if (!_disposed)
            {
                if (Handle != IntPtr.Zero)
                {
                    ZygosNative.zygos_module_deinit(Handle);
                    Handle = IntPtr.Zero;
                }
                _disposed = true;
            }
        }
    }

    public sealed class ZygosInstance : IDisposable
    {
        internal IntPtr Handle { get; private set; }
        private readonly ZygosStore _store;
        private bool _disposed;

        public ZygosInstance(ZygosStore store, ZygosModule module, ZygosLinker? linker = null)
        {
            ArgumentNullException.ThrowIfNull(store);
            ArgumentNullException.ThrowIfNull(module);
            store.ThrowIfDisposed();
            module.ThrowIfDisposed();
            linker?.ThrowIfDisposed();
            _store = store;

            IntPtr linkerHandle = linker?.Handle ?? IntPtr.Zero;
            int rc = ZygosNative.zygos_instantiate(store.Handle, module.Handle, linkerHandle, out IntPtr instanceHandle);
            if (rc != 0 || instanceHandle == IntPtr.Zero)
            {
                string? hostErr = _store.GetHostException();
                if (!string.IsNullOrEmpty(hostErr))
                {
                    _store.ClearHostException();
                    throw new InvalidOperationException($"Failed to instantiate WASM module: {hostErr} (error code: {rc})");
                }
                throw new InvalidOperationException($"Failed to instantiate WASM module, error code: {rc}");
            }
            Handle = instanceHandle;
        }

        public ZygosValue[] Invoke(uint funcIndex, params ZygosValue[] args)
        {
            ThrowIfDisposed();
            ArgumentNullException.ThrowIfNull(args);
            _store.ClearHostException();

            var results = new ZygosValue[16];
            int rc = ZygosNative.zygos_invoke(
                _store.Handle,
                Handle,
                funcIndex,
                args,
                (uint)args.Length,
                results,
                (uint)results.Length,
                out UIntPtr outLen);

            if (rc != 0)
            {
                string? hostErr = _store.GetHostException();
                if (!string.IsNullOrEmpty(hostErr))
                {
                    _store.ClearHostException();
                    throw new InvalidOperationException($"Guest invocation failed with host exception: {hostErr}");
                }
                throw new InvalidOperationException($"Guest function invocation at index {funcIndex} failed with trap code {rc}.");
            }

            ulong rawCount = outLen.ToUInt64();
            int count = rawCount > (ulong)results.Length ? results.Length : (int)rawCount;
            var finalResults = new ZygosValue[count];
            Array.Copy(results, finalResults, count);
            return finalResults;
        }

        public ZygosValue[] Invoke(string exportName, params ZygosValue[] args)
        {
            ThrowIfDisposed();
            ArgumentNullException.ThrowIfNull(exportName);
            ArgumentNullException.ThrowIfNull(args);
            _store.ClearHostException();

            var results = new ZygosValue[16];
            int rc = ZygosNative.zygos_invoke_by_name(
                _store.Handle,
                Handle,
                exportName,
                args,
                (uint)args.Length,
                results,
                (uint)results.Length,
                out UIntPtr outLen);

            if (rc != 0)
            {
                string? hostErr = _store.GetHostException();
                if (!string.IsNullOrEmpty(hostErr))
                {
                    _store.ClearHostException();
                    throw new InvalidOperationException($"Guest invocation failed with host exception: {hostErr}");
                }
                throw new InvalidOperationException($"Guest function invocation '{exportName}' failed with trap code {rc}.");
            }

            ulong rawCount = outLen.ToUInt64();
            int count = rawCount > (ulong)results.Length ? results.Length : (int)rawCount;
            var finalResults = new ZygosValue[count];
            Array.Copy(results, finalResults, count);
            return finalResults;
        }

        public unsafe Span<byte> GetMemorySpan()
        {
            ThrowIfDisposed();
            IntPtr memPtr = ZygosNative.zygos_instance_get_memory(_store.Handle, Handle, out UIntPtr size);
            ulong byteLen = size.ToUInt64();
            if (memPtr == IntPtr.Zero || byteLen == 0)
                return Span<byte>.Empty;
            if (byteLen > int.MaxValue)
                throw new OverflowException("Linear memory size exceeds Span<byte> maximum length (Int32.MaxValue).");
            return new Span<byte>((void*)memPtr, (int)byteLen);
        }

        public int GuestAlloc(int size)
        {
            ThrowIfDisposed();
            ArgumentOutOfRangeException.ThrowIfNegative(size);
            int rc = ZygosNative.zygos_guest_alloc(_store.Handle, Handle, (UIntPtr)size, out int offset);
            if (rc != 0)
                throw new InvalidOperationException($"Guest malloc failed with code {rc}");
            return offset;
        }

        public void GuestFree(int offset, int size)
        {
            ThrowIfDisposed();
            ArgumentOutOfRangeException.ThrowIfNegative(size);
            int rc = ZygosNative.zygos_guest_free(_store.Handle, Handle, offset, (UIntPtr)size);
            if (rc != 0)
                throw new InvalidOperationException($"Guest free failed with code {rc}");
        }

        public int GuestCopyString(string str)
        {
            ThrowIfDisposed();
            ArgumentNullException.ThrowIfNull(str);
            int rc = ZygosNative.zygos_guest_copy_string(_store.Handle, Handle, str, out int offset);
            if (rc != 0)
                throw new InvalidOperationException($"Guest copy string failed with code {rc}");
            return offset;
        }

        public int GuestCopyBuffer(byte[] buffer)
        {
            ThrowIfDisposed();
            ArgumentNullException.ThrowIfNull(buffer);
            int rc = ZygosNative.zygos_guest_copy_buffer(_store.Handle, Handle, buffer, (UIntPtr)buffer.Length, out int offset);
            if (rc != 0)
                throw new InvalidOperationException($"Guest copy buffer failed with code {rc}");
            return offset;
        }

        private void ThrowIfDisposed()
        {
            if (_disposed || Handle == IntPtr.Zero)
                throw new ObjectDisposedException(nameof(ZygosInstance));
            _store.ThrowIfDisposed();
        }

        public void Dispose()
        {
            if (!_disposed)
            {
                if (Handle != IntPtr.Zero)
                {
                    ZygosNative.zygos_instance_deinit(Handle);
                    Handle = IntPtr.Zero;
                }
                _disposed = true;
            }
        }
    }
}
