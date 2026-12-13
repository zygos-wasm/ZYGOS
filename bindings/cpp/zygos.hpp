#ifndef ZYGOS_HPP
#define ZYGOS_HPP

#include <cstdint>
#include <exception>
#include <limits>
#include <stdexcept>
#include <string>
#include <vector>

#include "../../src/zygos.h"

namespace zygos {

// Base error class for C++ exceptions wrapping ZYGOS FFI status codes
class Error : public std::runtime_error {
public:
    explicit Error(int32_t code)
        : std::runtime_error("ZYGOS FFI Error: " + std::to_string(code)), code_(code) {}

    explicit Error(int32_t code, const std::string& msg)
        : std::runtime_error(msg + " (error code: " + std::to_string(code) + ")"), code_(code) {}

    int32_t code() const { return code_; }

private:
    int32_t code_;
};

inline void check_rc(int32_t rc, const std::string& context = "", zygos_store_t* store = nullptr) {
    if (rc != ZYGOS_SUCCESS) {
        if (store) {
            size_t exc_len = 0;
            const uint8_t* exc_ptr = zygos_get_host_exception(store, &exc_len);
            if (exc_ptr && exc_len > 0) {
                std::string host_msg(reinterpret_cast<const char*>(exc_ptr), exc_len);
                zygos_clear_host_exception(store);
                throw Error(rc, context.empty() ? host_msg : context + ": " + host_msg);
            }
        }
        throw Error(rc, context);
    }
}

inline uint32_t checked_u32_size(size_t size, const char* context) {
    if (size > std::numeric_limits<uint32_t>::max()) {
        throw std::length_error(std::string(context) + ": size exceeds UINT32_MAX");
    }
    return static_cast<uint32_t>(size);
}

// RAII C++ wrapper for Store
class Store {
public:
    Store() {
        store_ptr_ = zygos_store_init();
        if (!store_ptr_) {
            throw std::runtime_error("Failed to initialize ZYGOS Store");
        }
    }

    ~Store() {
        if (store_ptr_) {
            zygos_store_deinit(store_ptr_);
            store_ptr_ = nullptr;
        }
    }

    // Disable copy
    Store(const Store&) = delete;
    Store& operator=(const Store&) = delete;

    // Allow move
    Store(Store&& other) noexcept : store_ptr_(other.store_ptr_) {
        other.store_ptr_ = nullptr;
    }
    Store& operator=(Store&& other) noexcept {
        if (this != &other) {
            if (store_ptr_) zygos_store_deinit(store_ptr_);
            store_ptr_ = other.store_ptr_;
            other.store_ptr_ = nullptr;
        }
        return *this;
    }

    zygos_store_t* get() const { return store_ptr_; }

    std::string get_host_exception() const {
        if (!store_ptr_) return {};
        size_t len = 0;
        const uint8_t* ptr = zygos_get_host_exception(store_ptr_, &len);
        if (!ptr || len == 0) return {};
        return std::string(reinterpret_cast<const char*>(ptr), len);
    }

    void clear_host_exception() const {
        if (store_ptr_) {
            zygos_clear_host_exception(store_ptr_);
        }
    }

private:
    zygos_store_t* store_ptr_ = nullptr;
};

// RAII C++ wrapper for Linker
class Linker {
public:
    Linker() {
        linker_ptr_ = zygos_linker_init();
        if (!linker_ptr_) {
            throw std::runtime_error("Failed to initialize ZYGOS Linker");
        }
    }

    ~Linker() {
        if (linker_ptr_) {
            zygos_linker_deinit(linker_ptr_);
            linker_ptr_ = nullptr;
        }
    }

    Linker(const Linker&) = delete;
    Linker& operator=(const Linker&) = delete;

    Linker(Linker&& other) noexcept : linker_ptr_(other.linker_ptr_) {
        other.linker_ptr_ = nullptr;
    }
    Linker& operator=(Linker&& other) noexcept {
        if (this != &other) {
            if (linker_ptr_) zygos_linker_deinit(linker_ptr_);
            linker_ptr_ = other.linker_ptr_;
            other.linker_ptr_ = nullptr;
        }
        return *this;
    }

    zygos_linker_t* get() const { return linker_ptr_; }

    void define_func(
        const Store& store,
        const std::string& module_name,
        const std::string& name,
        const std::vector<uint8_t>& param_types,
        const std::vector<uint8_t>& result_types,
        zygos_host_fn host_fn
    ) {
        if (!store.get() || !linker_ptr_) {
            throw std::runtime_error("Cannot define_func on moved-from Store or Linker");
        }
        uint32_t params_len = checked_u32_size(param_types.size(), "define_func params");
        uint32_t results_len = checked_u32_size(result_types.size(), "define_func results");
        int32_t rc = zygos_linker_define_func(
            store.get(),
            linker_ptr_,
            module_name.c_str(),
            name.c_str(),
            param_types.empty() ? nullptr : param_types.data(),
            params_len,
            result_types.empty() ? nullptr : result_types.data(),
            results_len,
            host_fn
        );
        check_rc(rc, "define_func", store.get());
    }

private:
    zygos_linker_t* linker_ptr_ = nullptr;
};

// RAII C++ wrapper for Module
class Module {
public:
    explicit Module(const std::vector<uint8_t>& bytes) {
        int32_t rc = zygos_module_decode(bytes.empty() ? nullptr : bytes.data(), bytes.size(), &module_ptr_);
        check_rc(rc, "module_decode");
        if (!module_ptr_) {
            throw std::runtime_error("zygos_module_decode returned null module");
        }
    }

    ~Module() {
        if (module_ptr_) {
            zygos_module_deinit(module_ptr_);
            module_ptr_ = nullptr;
        }
    }

    Module(const Module&) = delete;
    Module& operator=(const Module&) = delete;

    Module(Module&& other) noexcept : module_ptr_(other.module_ptr_) {
        other.module_ptr_ = nullptr;
    }
    Module& operator=(Module&& other) noexcept {
        if (this != &other) {
            if (module_ptr_) zygos_module_deinit(module_ptr_);
            module_ptr_ = other.module_ptr_;
            other.module_ptr_ = nullptr;
        }
        return *this;
    }

    zygos_module_t* get() const { return module_ptr_; }

private:
    zygos_module_t* module_ptr_ = nullptr;
};

// RAII C++ wrapper for Instance
class Instance {
public:
    Instance(const Store& store, const Module& module, const Linker& linker) {
        if (!store.get() || !module.get() || !linker.get()) {
            throw std::runtime_error("Cannot instantiate with moved-from Store, Module, or Linker");
        }
        store.clear_host_exception();
        int32_t rc = zygos_instantiate(store.get(), module.get(), linker.get(), &instance_ptr_);
        check_rc(rc, "instantiate", store.get());
        if (!instance_ptr_) {
            throw std::runtime_error("zygos_instantiate returned null instance");
        }
    }

    ~Instance() {
        if (instance_ptr_) {
            zygos_instance_deinit(instance_ptr_);
            instance_ptr_ = nullptr;
        }
    }

    Instance(const Instance&) = delete;
    Instance& operator=(const Instance&) = delete;

    Instance(Instance&& other) noexcept : instance_ptr_(other.instance_ptr_) {
        other.instance_ptr_ = nullptr;
    }
    Instance& operator=(Instance&& other) noexcept {
        if (this != &other) {
            if (instance_ptr_) zygos_instance_deinit(instance_ptr_);
            instance_ptr_ = other.instance_ptr_;
            other.instance_ptr_ = nullptr;
        }
        return *this;
    }

    zygos_instance_t* get() const { return instance_ptr_; }

    std::vector<zygos_value> invoke(
        const Store& store,
        uint32_t func_idx,
        const std::vector<zygos_value>& args,
        size_t results_cap = 16
    ) {
        if (!store.get() || !instance_ptr_) {
            throw std::runtime_error("Cannot invoke on moved-from Store or Instance");
        }
        uint32_t args_len = checked_u32_size(args.size(), "invoke args");
        uint32_t res_cap = checked_u32_size(results_cap, "invoke results_cap");

        std::vector<zygos_value> results(res_cap);
        size_t results_len = 0;
        store.clear_host_exception();
        int32_t rc = zygos_invoke(
            store.get(),
            instance_ptr_,
            func_idx,
            args.empty() ? nullptr : args.data(),
            args_len,
            results.empty() ? nullptr : results.data(),
            res_cap,
            &results_len
        );
        check_rc(rc, "invoke", store.get());
        results.resize(results_len <= res_cap ? results_len : res_cap);
        return results;
    }

    std::vector<zygos_value> invoke_by_name(
        const Store& store,
        const std::string& name,
        const std::vector<zygos_value>& args,
        size_t results_cap = 16
    ) {
        if (!store.get() || !instance_ptr_) {
            throw std::runtime_error("Cannot invoke_by_name on moved-from Store or Instance");
        }
        uint32_t args_len = checked_u32_size(args.size(), "invoke_by_name args");
        uint32_t res_cap = checked_u32_size(results_cap, "invoke_by_name results_cap");

        std::vector<zygos_value> results(res_cap);
        size_t results_len = 0;
        store.clear_host_exception();
        int32_t rc = zygos_invoke_by_name(
            store.get(),
            instance_ptr_,
            name.c_str(),
            args.empty() ? nullptr : args.data(),
            args_len,
            results.empty() ? nullptr : results.data(),
            res_cap,
            &results_len
        );
        check_rc(rc, "invoke_by_name", store.get());
        results.resize(results_len <= res_cap ? results_len : res_cap);
        return results;
    }

    // Zero-copy access to linear memory
    uint8_t* get_memory(const Store& store, size_t& out_size) {
        out_size = 0;
        if (!store.get() || !instance_ptr_) return nullptr;
        return zygos_instance_get_memory(store.get(), instance_ptr_, &out_size);
    }

private:
    zygos_instance_t* instance_ptr_ = nullptr;
};

} // namespace zygos

#endif // ZYGOS_HPP
