pub const c = struct {
    pub const LLVMContextRef = ?*anyopaque;
    pub const LLVMModuleRef = ?*anyopaque;
    pub const LLVMTypeRef = ?*anyopaque;
    pub const LLVMValueRef = ?*anyopaque;
    pub const LLVMBasicBlockRef = ?*anyopaque;
    pub const LLVMBuilderRef = ?*anyopaque;
    pub const LLVMTargetMachineRef = ?*anyopaque;
    pub const LLVMTargetRef = ?*anyopaque;

    pub const LLVMObjectFile = 1;
    pub const LLVMRelocPIC = 2;
    pub const LLVMCodeGenLevelNone = 0;
    pub const LLVMCodeGenLevelLess = 1;
    pub const LLVMCodeGenLevelDefault = 2;
    pub const LLVMCodeGenLevelAggressive = 3;
    pub const LLVMCodeModelDefault = 0;
    pub const LLVMDLLExportStorageClass: c_int = 2;

    pub const LLVMIntEQ: c_int = 32;
    pub const LLVMIntNE: c_int = 33;
    pub const LLVMIntUGT: c_int = 34;
    pub const LLVMIntUGE: c_int = 35;
    pub const LLVMIntULT: c_int = 36;
    pub const LLVMIntULE: c_int = 37;
    pub const LLVMIntSGT: c_int = 38;
    pub const LLVMIntSGE: c_int = 39;
    pub const LLVMIntSLT: c_int = 40;
    pub const LLVMIntSLE: c_int = 41;

    pub const LLVMRealOEQ: c_int = 1;
    pub const LLVMRealOGT: c_int = 2;
    pub const LLVMRealOGE: c_int = 3;
    pub const LLVMRealOLT: c_int = 4;
    pub const LLVMRealOLE: c_int = 5;
    pub const LLVMRealONE: c_int = 6;
    pub const LLVMRealULT: c_int = 11;
    pub const LLVMRealUNE: c_int = 14;

    pub extern fn LLVMContextCreate() LLVMContextRef;
    pub extern fn LLVMContextDispose(C: LLVMContextRef) void;
    pub extern fn LLVMModuleCreateWithNameInContext(ModuleID: [*:0]const u8, C: LLVMContextRef) LLVMModuleRef;
    pub extern fn LLVMSetTarget(M: LLVMModuleRef, Triple: [*:0]const u8) void;
    pub extern fn LLVMDisposeModule(M: LLVMModuleRef) void;
    pub extern fn LLVMPrintModuleToFile(M: LLVMModuleRef, Filename: [*:0]const u8, ErrorMessage: *?[*:0]u8) i32;

    pub extern fn LLVMInt1TypeInContext(C: LLVMContextRef) LLVMTypeRef;
    pub extern fn LLVMInt8TypeInContext(C: LLVMContextRef) LLVMTypeRef;
    pub extern fn LLVMInt16TypeInContext(C: LLVMContextRef) LLVMTypeRef;
    pub extern fn LLVMInt32TypeInContext(C: LLVMContextRef) LLVMTypeRef;
    pub extern fn LLVMInt64TypeInContext(C: LLVMContextRef) LLVMTypeRef;
    pub extern fn LLVMFloatTypeInContext(C: LLVMContextRef) LLVMTypeRef;
    pub extern fn LLVMDoubleTypeInContext(C: LLVMContextRef) LLVMTypeRef;
    pub extern fn LLVMVoidTypeInContext(C: LLVMContextRef) LLVMTypeRef;
    pub extern fn LLVMPointerType(ElementType: LLVMTypeRef, AddressSpace: u32) LLVMTypeRef;
    pub extern fn LLVMVectorType(ElementType: LLVMTypeRef, ElementCount: u32) LLVMTypeRef;
    pub extern fn LLVMConstVector(ScalarConstantVals: [*]const LLVMValueRef, Size: u32) LLVMValueRef;
    pub extern fn LLVMConstNull(Ty: LLVMTypeRef) LLVMValueRef;
    pub extern fn LLVMPrintModuleToString(M: LLVMModuleRef) ?[*:0]u8;

    pub extern fn LLVMStructCreateNamed(C: LLVMContextRef, Name: [*:0]const u8) LLVMTypeRef;
    pub extern fn LLVMStructSetBody(StructTy: LLVMTypeRef, ElementTypes: [*]const LLVMTypeRef, ElementCount: u32, Packed: i32) void;
    pub extern fn LLVMBuildStructGEP2(B: LLVMBuilderRef, Ty: LLVMTypeRef, PointerVal: LLVMValueRef, Idx: u32, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildGEP2(B: LLVMBuilderRef, Ty: LLVMTypeRef, PointerVal: LLVMValueRef, Indices: [*]const LLVMValueRef, NumIndices: u32, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildLoad2(B: LLVMBuilderRef, Ty: LLVMTypeRef, PointerVal: LLVMValueRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildStore(B: LLVMBuilderRef, Val: LLVMValueRef, PointerVal: LLVMValueRef) LLVMValueRef;
    pub extern fn LLVMBuildAlloca(B: LLVMBuilderRef, Ty: LLVMTypeRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildCall2(B: LLVMBuilderRef, FnTy: LLVMTypeRef, Fn: LLVMValueRef, Args: [*]const LLVMValueRef, NumArgs: u32, Name: [*:0]const u8) LLVMValueRef;

    pub extern fn LLVMFunctionType(ReturnType: LLVMTypeRef, ParamTypes: [*]const LLVMTypeRef, ParamCount: u32, IsVarArg: i32) LLVMTypeRef;
    pub extern fn LLVMAddFunction(M: LLVMModuleRef, Name: [*:0]const u8, FunctionTy: LLVMTypeRef) LLVMValueRef;
    pub extern fn LLVMGetNamedFunction(M: LLVMModuleRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMAddTargetDependentFunctionAttr(F: LLVMValueRef, A: [*:0]const u8, V: [*:0]const u8) void;
    pub extern fn LLVMSetDLLStorageClass(Global: LLVMValueRef, Class: c_int) void;
    pub extern fn LLVMAppendBasicBlockInContext(C: LLVMContextRef, Fn: LLVMValueRef, Name: [*:0]const u8) LLVMBasicBlockRef;
    pub extern fn LLVMGetBasicBlockTerminator(BB: LLVMBasicBlockRef) LLVMValueRef;
    pub extern fn LLVMGetParam(Fn: LLVMValueRef, Index: u32) LLVMValueRef;

    pub extern fn LLVMCreateBuilderInContext(C: LLVMContextRef) LLVMBuilderRef;
    pub extern fn LLVMDisposeBuilder(Builder: LLVMBuilderRef) void;
    pub extern fn LLVMPositionBuilderAtEnd(Builder: LLVMBuilderRef, Block: LLVMBasicBlockRef) void;
    pub extern fn LLVMGetInsertBlock(Builder: LLVMBuilderRef) LLVMBasicBlockRef;

    pub extern fn LLVMConstInt(IntTy: LLVMTypeRef, N: u64, SignExtend: i32) LLVMValueRef;
    pub extern fn LLVMConstReal(RealTy: LLVMTypeRef, N: f64) LLVMValueRef;
    pub extern fn LLVMTypeOf(Val: LLVMValueRef) LLVMTypeRef;

    pub extern fn LLVMBuildAdd(B: LLVMBuilderRef, LHS: LLVMValueRef, RHS: LLVMValueRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildSub(B: LLVMBuilderRef, LHS: LLVMValueRef, RHS: LLVMValueRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildMul(B: LLVMBuilderRef, LHS: LLVMValueRef, RHS: LLVMValueRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildUDiv(B: LLVMBuilderRef, LHS: LLVMValueRef, RHS: LLVMValueRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildSDiv(B: LLVMBuilderRef, LHS: LLVMValueRef, RHS: LLVMValueRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildURem(B: LLVMBuilderRef, LHS: LLVMValueRef, RHS: LLVMValueRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildSRem(B: LLVMBuilderRef, LHS: LLVMValueRef, RHS: LLVMValueRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildAnd(B: LLVMBuilderRef, LHS: LLVMValueRef, RHS: LLVMValueRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildOr(B: LLVMBuilderRef, LHS: LLVMValueRef, RHS: LLVMValueRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildXor(B: LLVMBuilderRef, LHS: LLVMValueRef, RHS: LLVMValueRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildShl(B: LLVMBuilderRef, LHS: LLVMValueRef, RHS: LLVMValueRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildLShr(B: LLVMBuilderRef, LHS: LLVMValueRef, RHS: LLVMValueRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildAShr(B: LLVMBuilderRef, LHS: LLVMValueRef, RHS: LLVMValueRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildFNeg(B: LLVMBuilderRef, V: LLVMValueRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildFAdd(B: LLVMBuilderRef, LHS: LLVMValueRef, RHS: LLVMValueRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildFSub(B: LLVMBuilderRef, LHS: LLVMValueRef, RHS: LLVMValueRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildFMul(B: LLVMBuilderRef, LHS: LLVMValueRef, RHS: LLVMValueRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildFDiv(B: LLVMBuilderRef, LHS: LLVMValueRef, RHS: LLVMValueRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildFCmp(B: LLVMBuilderRef, Op: c_int, LHS: LLVMValueRef, RHS: LLVMValueRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildSelect(B: LLVMBuilderRef, If: LLVMValueRef, Then: LLVMValueRef, Else: LLVMValueRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildBr(B: LLVMBuilderRef, Dest: LLVMBasicBlockRef) LLVMValueRef;
    pub extern fn LLVMBuildCondBr(B: LLVMBuilderRef, If: LLVMValueRef, Then: LLVMBasicBlockRef, Else: LLVMBasicBlockRef) LLVMValueRef;
    pub extern fn LLVMBuildSwitch(B: LLVMBuilderRef, V: LLVMValueRef, Else: LLVMBasicBlockRef, NumCases: u32) LLVMValueRef;
    pub extern fn LLVMAddCase(Switch: LLVMValueRef, OnVal: LLVMValueRef, Dest: LLVMBasicBlockRef) void;
    pub extern fn LLVMBuildICmp(B: LLVMBuilderRef, Op: c_int, LHS: LLVMValueRef, RHS: LLVMValueRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildRet(B: LLVMBuilderRef, V: LLVMValueRef) LLVMValueRef;
    pub extern fn LLVMBuildZExt(B: LLVMBuilderRef, Val: LLVMValueRef, DestTy: LLVMTypeRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildSExt(B: LLVMBuilderRef, Val: LLVMValueRef, DestTy: LLVMTypeRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildTrunc(B: LLVMBuilderRef, Val: LLVMValueRef, DestTy: LLVMTypeRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildFPToUI(B: LLVMBuilderRef, Val: LLVMValueRef, DestTy: LLVMTypeRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildFPToSI(B: LLVMBuilderRef, Val: LLVMValueRef, DestTy: LLVMTypeRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildUIToFP(B: LLVMBuilderRef, Val: LLVMValueRef, DestTy: LLVMTypeRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildSIToFP(B: LLVMBuilderRef, Val: LLVMValueRef, DestTy: LLVMTypeRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildFPTrunc(B: LLVMBuilderRef, Val: LLVMValueRef, DestTy: LLVMTypeRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildFPExt(B: LLVMBuilderRef, Val: LLVMValueRef, DestTy: LLVMTypeRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildPtrToInt(B: LLVMBuilderRef, Val: LLVMValueRef, DestTy: LLVMTypeRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildIntToPtr(B: LLVMBuilderRef, Val: LLVMValueRef, DestTy: LLVMTypeRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildBitCast(B: LLVMBuilderRef, Val: LLVMValueRef, DestTy: LLVMTypeRef, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMBuildUnreachable(B: LLVMBuilderRef) LLVMValueRef;
    pub extern fn LLVMBuildFence(B: LLVMBuilderRef, ordering: c_int, singleThread: i32, Name: [*:0]const u8) LLVMValueRef;
    pub extern fn LLVMSetOrdering(Instruction: LLVMValueRef, Ordering: c_int) void;
    pub extern fn LLVMSetVolatile(Instruction: LLVMValueRef, IsVolatile: i32) void;
    pub extern fn LLVMSetAlignment(V: LLVMValueRef, Bytes: u32) void;
    pub extern fn LLVMBuildAtomicRMW(B: LLVMBuilderRef, OP: c_int, PTR: LLVMValueRef, VAL: LLVMValueRef, ordering: c_int, singleThread: i32) LLVMValueRef;

    // Target machine emission functions
    pub extern fn LLVMGetDefaultTargetTriple() ?[*:0]u8;
    pub extern fn LLVMGetTargetFromTriple(Triple: [*:0]const u8, T: *LLVMTargetRef, ErrorMessage: *?[*:0]u8) i32;
    pub extern fn LLVMCreateTargetMachine(T: LLVMTargetRef, Triple: [*:0]const u8, CPU: [*:0]const u8, Features: [*:0]const u8, Level: c_int, Reloc: c_int, CodeModel: c_int) LLVMTargetMachineRef;
    pub extern fn LLVMDisposeTargetMachine(T: LLVMTargetMachineRef) void;
    pub extern fn LLVMTargetMachineEmitToFile(T: LLVMTargetMachineRef, M: LLVMModuleRef, Filename: [*:0]u8, codegen: c_int, ErrorMessage: *?[*:0]u8) i32;
    pub extern fn LLVMDisposeMessage(Message: [*:0]u8) void;
    pub extern fn LLVMGetHostCPUName() ?[*:0]u8;
    pub extern fn LLVMGetHostCPUFeatures() ?[*:0]u8;

    pub extern fn LLVMInitializeX86TargetInfo() void;
    pub extern fn LLVMInitializeX86Target() void;
    pub extern fn LLVMInitializeX86TargetMC() void;
    pub extern fn LLVMInitializeX86AsmPrinter() void;

    pub extern fn LLVMInitializeAArch64TargetInfo() void;
    pub extern fn LLVMInitializeAArch64Target() void;
    pub extern fn LLVMInitializeAArch64TargetMC() void;
    pub extern fn LLVMInitializeAArch64AsmPrinter() void;

    pub extern fn LLVMInitializeRISCVTargetInfo() void;
    pub extern fn LLVMInitializeRISCVTarget() void;
    pub extern fn LLVMInitializeRISCVTargetMC() void;
    pub extern fn LLVMInitializeRISCVAsmPrinter() void;

    pub const LLVMTargetDataRef = ?*opaque {};
    pub extern fn LLVMCreateTargetDataLayout(T: LLVMTargetMachineRef) LLVMTargetDataRef;
    pub extern fn LLVMDisposeTargetData(TD: LLVMTargetDataRef) void;
    pub extern fn LLVMCopyStringRepOfTargetData(TD: LLVMTargetDataRef) ?[*:0]u8;
    pub extern fn LLVMSetDataLayout(M: LLVMModuleRef, DataLayoutStr: [*:0]const u8) void;

    // Fatal error handling
    pub const LLVMFatalErrorHandler = *const fn (Reason: [*c]const u8) callconv(.c) noreturn;
    pub extern fn LLVMInstallFatalErrorHandler(Handler: LLVMFatalErrorHandler) void;
    pub extern fn LLVMResetFatalErrorHandler() void;
};

pub fn applyTargetDataLayout(llvm_mod: c.LLVMModuleRef, machine: c.LLVMTargetMachineRef) void {
    const td = c.LLVMCreateTargetDataLayout(machine) orelse return;
    defer c.LLVMDisposeTargetData(td);
    const str = c.LLVMCopyStringRepOfTargetData(td) orelse return;
    defer c.LLVMDisposeMessage(str);
    c.LLVMSetDataLayout(llvm_mod, str);
}
