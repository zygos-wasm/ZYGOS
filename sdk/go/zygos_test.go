package zygos

import "testing"

func TestSdkStoreModuleInstanceAdd(t *testing.T) {
	wasm := []byte{
		0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
		0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F,
		0x03, 0x02, 0x01, 0x00,
		0x05, 0x03, 0x01, 0x00, 0x01,
		0x07, 0x10, 0x02, 0x03, 0x61, 0x64, 0x64, 0x00, 0x00, 0x06, 0x6D, 0x65, 0x6D, 0x6F, 0x72, 0x79, 0x02, 0x00,
		0x0A, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B,
	}

	store, err := NewStore()
	if err != nil {
		t.Fatalf("NewStore failed: %v", err)
	}
	defer store.Close()

	mod, err := NewModule(store, wasm)
	if err != nil {
		t.Fatalf("NewModule failed: %v", err)
	}
	defer mod.Close()

	inst, err := NewInstance(store, mod, nil)
	if err != nil {
		t.Fatalf("NewInstance failed: %v", err)
	}
	defer inst.Close()

	out, err := inst.InvokeByName("add", []Val{
		{Kind: ValI32, I32: 19},
		{Kind: ValI32, I32: 23},
	})
	if err != nil {
		t.Fatalf("InvokeByName failed: %v", err)
	}
	if len(out) != 1 || out[0].Kind != ValI32 || out[0].I32 != 42 {
		t.Fatalf("unexpected result: %+v", out)
	}
	if mem := inst.GetMemory(); len(mem) != 65536 {
		t.Fatalf("expected 65536 bytes linear memory, got %d", len(mem))
	}
}
