//! webgpu.zig — WASI-WebGPU Wasm-to-GPU Zero-Copy Bridge
//!
//! Provides a formal recursive-descent WGSL parser, typed AST, SPIR-V 1.5 bytecode
//! emission, and compute execution engine sharing linear memory buffers with zero copy.

pub const ast = @import("webgpu/ast.zig");
pub const parser = @import("webgpu/parser.zig");
pub const spirv = @import("webgpu/spirv.zig");
pub const types = @import("webgpu/types.zig");
pub const engine = @import("webgpu/engine.zig");

// AST & Lexer Re-exports
pub const WgslTokenType = ast.WgslTokenType;
pub const WgslToken = ast.WgslToken;
pub const WgslLexer = ast.WgslLexer;
pub const WgslDataType = ast.WgslDataType;
pub const StorageAccess = ast.StorageAccess;
pub const WgslBufferBinding = ast.WgslBufferBinding;
pub const BinaryOp = ast.BinaryOp;
pub const WgslExpr = ast.WgslExpr;
pub const WgslStmt = ast.WgslStmt;
pub const WgslComputeFunction = ast.WgslComputeFunction;
pub const WgslModule = ast.WgslModule;

// Parser Re-exports
pub const WgslParser = parser.WgslParser;

// SPIR-V Compiler Re-exports
pub const SpirvCompiler = spirv.SpirvCompiler;

// WebGPU Types & Descriptors Re-exports
pub const WebGpuAdapter = types.WebGpuAdapter;
pub const WebGpuDevice = types.WebGpuDevice;
pub const WebGpuQueue = types.WebGpuQueue;
pub const WebGpuBuffer = types.WebGpuBuffer;
pub const WebGpuShaderModule = types.WebGpuShaderModule;
pub const ExecutionBackend = types.ExecutionBackend;
pub const WebGpuComputePipeline = types.WebGpuComputePipeline;
pub const WebGpuBindGroupEntry = types.WebGpuBindGroupEntry;
pub const WebGpuBindGroup = types.WebGpuBindGroup;
pub const WebGpuCommand = types.WebGpuCommand;
pub const WebGpuCommandEncoder = types.WebGpuCommandEncoder;
pub const WebGpuCommandBuffer = types.WebGpuCommandBuffer;
pub const WebGpuComputePass = types.WebGpuComputePass;

// Execution Engine Re-exports
pub const executeCompute = engine.executeCompute;
