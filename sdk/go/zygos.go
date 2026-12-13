// Package zygos provides Go cgo bindings for the ZYGOS WebAssembly Native Runtime.
// (C) 2026 ZYGOS Contributors - MIT License
package zygos

/*
#cgo CFLAGS: -I${SRCDIR}/../../src
#cgo LDFLAGS: -lzygos
#include <stdlib.h>
#include "../../src/zygos.h"
*/
import "C"
import (
	"errors"
	"fmt"
	"math"
	"runtime"
	"unsafe"
)

// ValKind represents WebAssembly value types.
type ValKind uint32

const (
	ValI32       ValKind = C.ZYGOS_VAL_I32
	ValI64       ValKind = C.ZYGOS_VAL_I64
	ValF32       ValKind = C.ZYGOS_VAL_F32
	ValF64       ValKind = C.ZYGOS_VAL_F64
	ValExternRef ValKind = C.ZYGOS_VAL_EXTERNREF
	ValFuncRef   ValKind = C.ZYGOS_VAL_FUNCREF
)

// Val represents a typed WebAssembly value.
type Val struct {
	Kind ValKind
	I32  int32
	I64  int64
	F32  float32
	F64  float64
	Ref  unsafe.Pointer
}

// Store represents a ZYGOS execution context store.
type Store struct {
	ptr *C.zygos_store_t
}

// NewStore initializes a new Store.
func NewStore() (*Store, error) {
	ptr := C.zygos_store_init()
	if ptr == nil {
		return nil, errors.New("zygos: failed to initialize store")
	}
	return &Store{ptr: ptr}, nil
}

// GetHostException returns any pending host exception message on the Store.
func (s *Store) GetHostException() string {
	if s == nil || s.ptr == nil {
		return ""
	}
	var outLen C.size_t
	cMsg := C.zygos_get_host_exception(s.ptr, &outLen)
	runtime.KeepAlive(s)
	if cMsg == nil || outLen == 0 {
		return ""
	}
	return C.GoStringN((*C.char)(unsafe.Pointer(cMsg)), C.int(outLen))
}

// ClearHostException clears any pending host exception on the Store.
func (s *Store) ClearHostException() {
	if s != nil && s.ptr != nil {
		C.zygos_clear_host_exception(s.ptr)
		runtime.KeepAlive(s)
	}
}

// Close frees store resources.
func (s *Store) Close() {
	if s != nil && s.ptr != nil {
		C.zygos_store_deinit(s.ptr)
		s.ptr = nil
	}
}

// Linker manages host function bindings.
type Linker struct {
	ptr   *C.zygos_linker_t
	store *Store
}

// NewLinker initializes a Linker.
func NewLinker(store *Store) (*Linker, error) {
	if store == nil || store.ptr == nil {
		return nil, errors.New("zygos: invalid store")
	}
	ptr := C.zygos_linker_init()
	if ptr == nil {
		return nil, errors.New("zygos: failed to initialize linker")
	}
	return &Linker{
		ptr:   ptr,
		store: store,
	}, nil
}

// Close frees linker resources.
func (l *Linker) Close() {
	if l != nil && l.ptr != nil {
		C.zygos_linker_deinit(l.ptr)
		l.ptr = nil
	}
}

// Module represents a compiled WebAssembly module.
type Module struct {
	ptr *C.zygos_module_t
}

// NewModule decodes WASM bytes into a Module.
func NewModule(store *Store, wasmBytes []byte) (*Module, error) {
	if store == nil || store.ptr == nil {
		return nil, errors.New("zygos: invalid store")
	}
	if len(wasmBytes) == 0 {
		return nil, errors.New("empty WASM byte array")
	}
	var modPtr *C.zygos_module_t
	res := C.zygos_module_decode((*C.uint8_t)(unsafe.Pointer(&wasmBytes[0])), C.size_t(len(wasmBytes)), &modPtr)
	runtime.KeepAlive(wasmBytes)
	if res != C.ZYGOS_SUCCESS || modPtr == nil {
		return nil, fmt.Errorf("failed to decode WebAssembly module (code %d)", int(res))
	}
	return &Module{ptr: modPtr}, nil
}

// Close frees module resources.
func (m *Module) Close() {
	if m != nil && m.ptr != nil {
		C.zygos_module_deinit(m.ptr)
		m.ptr = nil
	}
}

// Instance represents an instantiated WebAssembly module.
type Instance struct {
	ptr   *C.zygos_instance_t
	store *Store
}

// NewInstance instantiates a Module.
func NewInstance(store *Store, module *Module, linker *Linker) (*Instance, error) {
	if store == nil || store.ptr == nil {
		return nil, errors.New("zygos: invalid store")
	}
	if module == nil || module.ptr == nil {
		return nil, errors.New("zygos: invalid module")
	}
	var lPtr *C.zygos_linker_t
	if linker != nil {
		if linker.ptr == nil {
			return nil, errors.New("zygos: closed linker")
		}
		lPtr = linker.ptr
	}
	var instPtr *C.zygos_instance_t
	store.ClearHostException()
	res := C.zygos_instantiate(store.ptr, module.ptr, lPtr, &instPtr)
	runtime.KeepAlive(store)
	runtime.KeepAlive(module)
	runtime.KeepAlive(linker)

	if res != C.ZYGOS_SUCCESS || instPtr == nil {
		if hostErr := store.GetHostException(); hostErr != "" {
			store.ClearHostException()
			return nil, fmt.Errorf("failed to instantiate WebAssembly module: %s (code %d)", hostErr, int(res))
		}
		return nil, fmt.Errorf("failed to instantiate WebAssembly module (code %d)", int(res))
	}
	return &Instance{ptr: instPtr, store: store}, nil
}

// InvokeByName invokes an exported WASM function by name with typed arguments and returns its results.
func (i *Instance) InvokeByName(funcName string, args []Val) ([]Val, error) {
	if i == nil || i.ptr == nil {
		return nil, errors.New("zygos: instance is closed")
	}
	if i.store == nil || i.store.ptr == nil {
		return nil, errors.New("zygos: store is closed")
	}
	if uint64(len(args)) > math.MaxUint32 {
		return nil, errors.New("zygos: argument count exceeds uint32 maximum")
	}

	cName := C.CString(funcName)
	defer C.free(unsafe.Pointer(cName))

	var cArgs []C.zygos_value
	var argsPtr *C.zygos_value
	if len(args) > 0 {
		cArgs = make([]C.zygos_value, len(args))
		for idx, a := range args {
			cArgs[idx].kind = C.zygos_val_kind(a.Kind)
			switch a.Kind {
			case ValI32:
				*(*int32)(unsafe.Pointer(&cArgs[idx].val)) = a.I32
			case ValI64:
				*(*int64)(unsafe.Pointer(&cArgs[idx].val)) = a.I64
			case ValF32:
				*(*float32)(unsafe.Pointer(&cArgs[idx].val)) = a.F32
			case ValF64:
				*(*float64)(unsafe.Pointer(&cArgs[idx].val)) = a.F64
			case ValExternRef, ValFuncRef:
				*(*unsafe.Pointer)(unsafe.Pointer(&cArgs[idx].val)) = a.Ref
			}
		}
		argsPtr = &cArgs[0]
	}

	var cResults [16]C.zygos_value
	var outLen C.size_t

	i.store.ClearHostException()
	res := C.zygos_invoke_by_name(
		i.store.ptr,
		i.ptr,
		cName,
		argsPtr,
		C.uint32_t(len(args)),
		&cResults[0],
		C.uint32_t(len(cResults)),
		&outLen,
	)
	runtime.KeepAlive(cArgs)
	runtime.KeepAlive(i)
	runtime.KeepAlive(i.store)

	if res != C.ZYGOS_SUCCESS {
		if hostErr := i.store.GetHostException(); hostErr != "" {
			i.store.ClearHostException()
			return nil, fmt.Errorf("WASM host exception: %s", hostErr)
		}
		return nil, fmt.Errorf("WASM function invocation failed with code %d", int(res))
	}

	n := int(outLen)
	if n > len(cResults) {
		n = len(cResults)
	}
	out := make([]Val, n)
	for idx := 0; idx < n; idx++ {
		r := cResults[idx]
		out[idx].Kind = ValKind(r.kind)
		switch out[idx].Kind {
		case ValI32:
			out[idx].I32 = *(*int32)(unsafe.Pointer(&r.val))
		case ValI64:
			out[idx].I64 = *(*int64)(unsafe.Pointer(&r.val))
		case ValF32:
			out[idx].F32 = *(*float32)(unsafe.Pointer(&r.val))
		case ValF64:
			out[idx].F64 = *(*float64)(unsafe.Pointer(&r.val))
		case ValExternRef, ValFuncRef:
			out[idx].Ref = *(*unsafe.Pointer)(unsafe.Pointer(&r.val))
		}
	}
	return out, nil
}

// GetMemory returns a zero-copy byte slice pointing to WASM linear memory.
func (i *Instance) GetMemory() []byte {
	if i == nil || i.ptr == nil || i.store == nil || i.store.ptr == nil {
		return nil
	}
	var outSize C.size_t
	memPtr := C.zygos_instance_get_memory(i.store.ptr, i.ptr, &outSize)
	runtime.KeepAlive(i)
	runtime.KeepAlive(i.store)
	if memPtr == nil || outSize == 0 || uint64(outSize) > math.MaxInt {
		return nil
	}
	return unsafe.Slice((*byte)(unsafe.Pointer(memPtr)), int(outSize))
}

// Close frees instance resources.
func (i *Instance) Close() {
	if i != nil && i.ptr != nil {
		C.zygos_instance_deinit(i.ptr)
		i.ptr = nil
	}
}
