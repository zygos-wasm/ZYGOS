package zygos

/*
#cgo CFLAGS: -I${SRCDIR}/../../../src
#cgo LDFLAGS: -lzygos
#include "zygos.h"
#include <stdlib.h>
*/
import "C"
import (
	"errors"
	"fmt"
	"math"
	"runtime"
	"unsafe"
)

type ValKind uint32

const (
	ValI32       ValKind = C.ZYGOS_VAL_I32
	ValI64       ValKind = C.ZYGOS_VAL_I64
	ValF32       ValKind = C.ZYGOS_VAL_F32
	ValF64       ValKind = C.ZYGOS_VAL_F64
	ValExternRef ValKind = C.ZYGOS_VAL_EXTERNREF
	ValFuncRef   ValKind = C.ZYGOS_VAL_FUNCREF
)

type Value struct {
	Kind ValKind
	I32  int32
	I64  int64
	F32  float32
	F64  float64
	Ref  unsafe.Pointer
}

func I32(v int32) Value {
	return Value{Kind: ValI32, I32: v}
}

func I64(v int64) Value {
	return Value{Kind: ValI64, I64: v}
}

func F32(v float32) Value {
	return Value{Kind: ValF32, F32: v}
}

func F64(v float64) Value {
	return Value{Kind: ValF64, F64: v}
}

func Version() uint32 {
	return uint32(C.zygos_version())
}

type Store struct {
	ptr *C.zygos_store_t
}

func NewStore() (*Store, error) {
	ptr := C.zygos_store_init()
	if ptr == nil {
		return nil, errors.New("zygos: failed to initialize store")
	}
	s := &Store{ptr: ptr}
	runtime.SetFinalizer(s, (*Store).Close)
	return s, nil
}

func (s *Store) Close() {
	if s != nil && s.ptr != nil {
		C.zygos_store_deinit(s.ptr)
		s.ptr = nil
	}
}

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

func (s *Store) ClearHostException() {
	if s != nil && s.ptr != nil {
		C.zygos_clear_host_exception(s.ptr)
		runtime.KeepAlive(s)
	}
}

type Linker struct {
	ptr *C.zygos_linker_t
}

func NewLinker() (*Linker, error) {
	ptr := C.zygos_linker_init()
	if ptr == nil {
		return nil, errors.New("zygos: failed to initialize linker")
	}
	l := &Linker{ptr: ptr}
	runtime.SetFinalizer(l, (*Linker).Close)
	return l, nil
}

func (l *Linker) Close() {
	if l != nil && l.ptr != nil {
		C.zygos_linker_deinit(l.ptr)
		l.ptr = nil
	}
}

type Module struct {
	ptr *C.zygos_module_t
}

func NewModule(wasmBytes []byte) (*Module, error) {
	if len(wasmBytes) == 0 {
		return nil, errors.New("zygos: empty bytecode slice")
	}
	var modPtr *C.zygos_module_t
	rc := C.zygos_module_decode((*C.uint8_t)(unsafe.Pointer(&wasmBytes[0])), C.size_t(len(wasmBytes)), &modPtr)
	runtime.KeepAlive(wasmBytes)
	if rc != C.ZYGOS_SUCCESS || modPtr == nil {
		return nil, fmt.Errorf("zygos: failed to decode module, code %d", int(rc))
	}
	m := &Module{ptr: modPtr}
	runtime.SetFinalizer(m, (*Module).Close)
	return m, nil
}

func (m *Module) Close() {
	if m != nil && m.ptr != nil {
		C.zygos_module_deinit(m.ptr)
		m.ptr = nil
	}
}

type Instance struct {
	ptr   *C.zygos_instance_t
	store *Store
}

func NewInstance(store *Store, module *Module, linker *Linker) (*Instance, error) {
	if store == nil || store.ptr == nil {
		return nil, errors.New("zygos: invalid store")
	}
	if module == nil || module.ptr == nil {
		return nil, errors.New("zygos: invalid module")
	}
	var linkerPtr *C.zygos_linker_t
	if linker != nil {
		if linker.ptr == nil {
			return nil, errors.New("zygos: closed linker")
		}
		linkerPtr = linker.ptr
	}

	var instPtr *C.zygos_instance_t
	rc := C.zygos_instantiate(store.ptr, module.ptr, linkerPtr, &instPtr)
	runtime.KeepAlive(store)
	runtime.KeepAlive(module)
	runtime.KeepAlive(linker)

	if rc != C.ZYGOS_SUCCESS || instPtr == nil {
		if hostErr := store.GetHostException(); hostErr != "" {
			store.ClearHostException()
			return nil, fmt.Errorf("zygos: host exception during instantiation: %s (code %d)", hostErr, int(rc))
		}
		return nil, fmt.Errorf("zygos: failed to instantiate module, code %d", int(rc))
	}

	inst := &Instance{ptr: instPtr, store: store}
	runtime.SetFinalizer(inst, (*Instance).Close)
	return inst, nil
}

func (inst *Instance) Close() {
	if inst != nil && inst.ptr != nil {
		C.zygos_instance_deinit(inst.ptr)
		inst.ptr = nil
	}
}

func (inst *Instance) InvokeByName(name string, args ...Value) ([]Value, error) {
	if inst == nil || inst.ptr == nil {
		return nil, errors.New("zygos: instance closed")
	}
	if inst.store == nil || inst.store.ptr == nil {
		return nil, errors.New("zygos: store closed")
	}
	if uint64(len(args)) > math.MaxUint32 {
		return nil, errors.New("zygos: argument count exceeds uint32 max")
	}

	cName := C.CString(name)
	defer C.free(unsafe.Pointer(cName))

	cArgs := make([]C.zygos_value, len(args))
	for i, a := range args {
		cArgs[i].kind = C.zygos_val_kind(a.Kind)
		switch a.Kind {
		case ValI32:
			*(*int32)(unsafe.Pointer(&cArgs[i].val)) = a.I32
		case ValI64:
			*(*int64)(unsafe.Pointer(&cArgs[i].val)) = a.I64
		case ValF32:
			*(*float32)(unsafe.Pointer(&cArgs[i].val)) = a.F32
		case ValF64:
			*(*float64)(unsafe.Pointer(&cArgs[i].val)) = a.F64
		case ValExternRef, ValFuncRef:
			*(*unsafe.Pointer)(unsafe.Pointer(&cArgs[i].val)) = a.Ref
		}
	}

	var cResults [16]C.zygos_value
	var outLen C.size_t

	var argsPtr *C.zygos_value
	if len(cArgs) > 0 {
		argsPtr = &cArgs[0]
	}

	inst.store.ClearHostException()
	rc := C.zygos_invoke_by_name(
		inst.store.ptr,
		inst.ptr,
		cName,
		argsPtr,
		C.uint32_t(len(args)),
		&cResults[0],
		C.uint32_t(len(cResults)),
		&outLen,
	)
	runtime.KeepAlive(cArgs)
	runtime.KeepAlive(inst)
	runtime.KeepAlive(inst.store)

	if rc != C.ZYGOS_SUCCESS {
		if hostErr := inst.store.GetHostException(); hostErr != "" {
			inst.store.ClearHostException()
			return nil, fmt.Errorf("zygos: host exception: %s", hostErr)
		}
		return nil, fmt.Errorf("zygos: invocation error code %d", int(rc))
	}

	n := int(outLen)
	if n > len(cResults) {
		n = len(cResults)
	}
	results := make([]Value, n)
	for i := 0; i < n; i++ {
		r := cResults[i]
		results[i].Kind = ValKind(r.kind)
		switch results[i].Kind {
		case ValI32:
			results[i].I32 = *(*int32)(unsafe.Pointer(&r.val))
		case ValI64:
			results[i].I64 = *(*int64)(unsafe.Pointer(&r.val))
		case ValF32:
			results[i].F32 = *(*float32)(unsafe.Pointer(&r.val))
		case ValF64:
			results[i].F64 = *(*float64)(unsafe.Pointer(&r.val))
		case ValExternRef, ValFuncRef:
			results[i].Ref = *(*unsafe.Pointer)(unsafe.Pointer(&r.val))
		}
	}

	return results, nil
}

func (inst *Instance) GetMemory() []byte {
	if inst == nil || inst.ptr == nil || inst.store == nil || inst.store.ptr == nil {
		return nil
	}
	var outSize C.size_t
	memPtr := C.zygos_instance_get_memory(inst.store.ptr, inst.ptr, &outSize)
	runtime.KeepAlive(inst)
	runtime.KeepAlive(inst.store)
	if memPtr == nil || outSize == 0 || uint64(outSize) > math.MaxInt {
		return nil
	}
	return unsafe.Slice((*byte)(unsafe.Pointer(memPtr)), int(outSize))
}
