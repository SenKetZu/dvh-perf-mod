#pragma once
// Minimal ABI-compatible stand-in for RC::CppUserModBase (UE4SS v4.0.0).
//
// UE4SS loads C++ mods from  Mods\<Name>\dlls\main.dll  and expects two exports:
//   CppUserModBase* start_mod();
//   void            uninstall_mod(CppUserModBase*);
// It keeps the returned pointer and calls virtual lifecycle hooks on it
// (on_unreal_init, on_program_start, on_update every 5 ms, ...).
//
// The UE4SS release does not ship its headers (and its Unreal header submodule is
// not public), so this header reproduces the parts of the class that matter for ABI
// compatibility, verified against UE4SS v4.0.0 source (UE4SS/include/Mod/CppUserModBase.hpp):
//   vptr | std::vector<std::shared_ptr<GUI::GUITab>>  GUITabs (24 B)
//        | std::wstring ModName, ModVersion, ModDescription, ModAuthors, ModIntendedSDKVersion (5 x 32 B)
//   = 192 bytes on x64 MSVC.
// All virtuals are no-ops: DBHNative does its work from its own worker thread.

#include <string>
#include <vector>

class CppUserModBaseAbi
{
public:
    CppUserModBaseAbi() = default;
    virtual ~CppUserModBaseAbi() = default;

    // Same declaration order as UE4SS v4.0.0 so the vtable slots line up.
    virtual void on_update() {}
    virtual void on_unreal_init() {}
    virtual void on_ui_init() {}
    virtual void on_program_start() {}
    virtual void on_lua_start_legacy_a() {}
    virtual void on_lua_start_legacy_b() {}
    virtual void on_lua_stop_legacy_a() {}
    virtual void on_lua_stop_legacy_b() {}
    virtual void on_dll_load() {}
    virtual void render_tab() {}
    virtual void on_lua_start_a() {}
    virtual void on_lua_start_b() {}
    virtual void on_lua_stop_a() {}
    virtual void on_lua_stop_b() {}
    virtual void on_cpp_mods_loaded() {}

protected:
    // Real class: std::vector<std::shared_ptr<GUI::GUITab>> - only the size matters here.
    std::vector<void*> GUITabs_;

public:
    std::wstring ModName;
    std::wstring ModVersion;
    std::wstring ModDescription;
    std::wstring ModAuthors;
    std::wstring ModIntendedSDKVersion;
};

static_assert(sizeof(CppUserModBaseAbi) == 8 + 24 + 5 * 32, "CppUserModBase ABI size mismatch");
