// Verilated -*- C++ -*-
// DESCRIPTION: Verilator output: Symbol table internal header
//
// Internal details; most calling programs do not need this header,
// unless using verilator public meta comments.

#ifndef VERILATED_VPCIE_EP__SYMS_H_
#define VERILATED_VPCIE_EP__SYMS_H_  // guard

#include "verilated.h"

// INCLUDE MODEL CLASS

#include "Vpcie_ep.h"

// INCLUDE MODULE CLASSES
#include "Vpcie_ep___024root.h"

// SYMS CLASS (contains all model state)
class alignas(VL_CACHE_LINE_BYTES)Vpcie_ep__Syms final : public VerilatedSyms {
  public:
    // INTERNAL STATE
    Vpcie_ep* const __Vm_modelp;
    VlDeleter __Vm_deleter;
    bool __Vm_didInit = false;

    // MODULE INSTANCE STATE
    Vpcie_ep___024root             TOP;

    // CONSTRUCTORS
    Vpcie_ep__Syms(VerilatedContext* contextp, const char* namep, Vpcie_ep* modelp);
    ~Vpcie_ep__Syms();

    // METHODS
    const char* name() { return TOP.name(); }
};

#endif  // guard
