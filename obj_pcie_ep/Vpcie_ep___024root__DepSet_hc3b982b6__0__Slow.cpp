// Verilated -*- C++ -*-
// DESCRIPTION: Verilator output: Design implementation internals
// See Vpcie_ep.h for the primary calling header

#include "Vpcie_ep__pch.h"
#include "Vpcie_ep__Syms.h"
#include "Vpcie_ep___024root.h"

#ifdef VL_DEBUG
VL_ATTR_COLD void Vpcie_ep___024root___dump_triggers__stl(Vpcie_ep___024root* vlSelf);
#endif  // VL_DEBUG

VL_ATTR_COLD void Vpcie_ep___024root___eval_triggers__stl(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___eval_triggers__stl\n"); );
    // Body
    vlSelf->__VstlTriggered.set(0U, (IData)(vlSelf->__VstlFirstIteration));
#ifdef VL_DEBUG
    if (VL_UNLIKELY(vlSymsp->_vm_contextp__->debug())) {
        Vpcie_ep___024root___dump_triggers__stl(vlSelf);
    }
#endif
}
