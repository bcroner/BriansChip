// Verilated -*- C++ -*-
// DESCRIPTION: Verilator output: Design implementation internals
// See Vpcie_ep.h for the primary calling header

#include "Vpcie_ep__pch.h"
#include "Vpcie_ep___024root.h"

VL_INLINE_OPT void Vpcie_ep___024root___ico_sequent__TOP__0(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___ico_sequent__TOP__0\n"); );
    // Body
    vlSelf->m_we_o = vlSelf->lnk_we_i;
    vlSelf->m_addr_o = (0x80000000ULL + (QData)((IData)(vlSelf->lnk_addr_i)));
    vlSelf->m_wdata_o = vlSelf->lnk_wdata_i;
    vlSelf->m_wmask_o = ((IData)(vlSelf->lnk_we_i) ? (IData)(vlSelf->lnk_wmask_i)
                          : 0U);
    vlSelf->lnk_ready_o = 0U;
    vlSelf->lnk_rdata_o = 0ULL;
    if (((IData)(vlSelf->lnk_req_i) & (0x1000000U <= vlSelf->lnk_addr_i))) {
        vlSelf->lnk_ready_o = 1U;
        vlSelf->lnk_rdata_o = ((0U == (vlSelf->lnk_addr_i 
                                       - (IData)(0x1000000U)))
                                ? vlSelf->pcie_ep__DOT__host_mbox
                                : ((8U == (vlSelf->lnk_addr_i 
                                           - (IData)(0x1000000U)))
                                    ? vlSelf->pcie_ep__DOT__ep_mbox
                                    : ((0x10U == (vlSelf->lnk_addr_i 
                                                  - (IData)(0x1000000U)))
                                        ? (QData)((IData)(
                                                          (1U 
                                                           & (~ (IData)(vlSelf->pcie_ep__DOT__host_pending)))))
                                        : 0ULL)));
    } else if ((2U == (IData)(vlSelf->pcie_ep__DOT__lst))) {
        vlSelf->lnk_ready_o = 1U;
        vlSelf->lnk_rdata_o = vlSelf->pcie_ep__DOT__rdata_q;
    }
    vlSelf->io_rdata_o = 0ULL;
    vlSelf->io_rdata_o = ((0U == (IData)(vlSelf->io_addr_i))
                           ? vlSelf->pcie_ep__DOT__host_mbox
                           : ((8U == (IData)(vlSelf->io_addr_i))
                               ? vlSelf->pcie_ep__DOT__ep_mbox
                               : ((0x10U == (IData)(vlSelf->io_addr_i))
                                   ? (((QData)((IData)(
                                                       (0U 
                                                        != (IData)(vlSelf->pcie_ep__DOT__lst)))) 
                                       << 2U) | (QData)((IData)(
                                                                (((IData)(vlSelf->lnk_up_i) 
                                                                  << 1U) 
                                                                 | (IData)(vlSelf->pcie_ep__DOT__host_pending)))))
                                   : ((0x18U == (IData)(vlSelf->io_addr_i))
                                       ? vlSelf->pcie_ep__DOT__count
                                       : 0ULL))));
}

void Vpcie_ep___024root___eval_ico(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___eval_ico\n"); );
    // Body
    if ((1ULL & vlSelf->__VicoTriggered.word(0U))) {
        Vpcie_ep___024root___ico_sequent__TOP__0(vlSelf);
    }
}

void Vpcie_ep___024root___eval_triggers__ico(Vpcie_ep___024root* vlSelf);

bool Vpcie_ep___024root___eval_phase__ico(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___eval_phase__ico\n"); );
    // Init
    CData/*0:0*/ __VicoExecute;
    // Body
    Vpcie_ep___024root___eval_triggers__ico(vlSelf);
    __VicoExecute = vlSelf->__VicoTriggered.any();
    if (__VicoExecute) {
        Vpcie_ep___024root___eval_ico(vlSelf);
    }
    return (__VicoExecute);
}

void Vpcie_ep___024root___eval_act(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___eval_act\n"); );
}

VL_INLINE_OPT void Vpcie_ep___024root___nba_sequent__TOP__0(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___nba_sequent__TOP__0\n"); );
    // Init
    CData/*1:0*/ __Vdly__pcie_ep__DOT__lst;
    __Vdly__pcie_ep__DOT__lst = 0;
    // Body
    __Vdly__pcie_ep__DOT__lst = vlSelf->pcie_ep__DOT__lst;
    if (vlSelf->rst_n) {
        if ((0U == (IData)(vlSelf->pcie_ep__DOT__lst))) {
            if (((IData)(vlSelf->lnk_req_i) & (0x1000000U 
                                               > vlSelf->lnk_addr_i))) {
                __Vdly__pcie_ep__DOT__lst = 1U;
            } else if ((((IData)(vlSelf->lnk_req_i) 
                         & (0x1000000U <= vlSelf->lnk_addr_i)) 
                        & (IData)(vlSelf->lnk_we_i))) {
                if ((0U == (vlSelf->lnk_addr_i - (IData)(0x1000000U)))) {
                    vlSelf->pcie_ep__DOT__host_mbox 
                        = vlSelf->lnk_wdata_i;
                    vlSelf->pcie_ep__DOT__host_pending = 1U;
                }
            }
        } else if ((1U == (IData)(vlSelf->pcie_ep__DOT__lst))) {
            if (vlSelf->m_gnt_i) {
                vlSelf->pcie_ep__DOT__count = (1ULL 
                                               + vlSelf->pcie_ep__DOT__count);
                vlSelf->pcie_ep__DOT__rdata_q = vlSelf->m_rdata_i;
                __Vdly__pcie_ep__DOT__lst = 2U;
            }
        } else if ((2U == (IData)(vlSelf->pcie_ep__DOT__lst))) {
            if ((1U & (~ (IData)(vlSelf->lnk_req_i)))) {
                __Vdly__pcie_ep__DOT__lst = 0U;
            }
        } else {
            __Vdly__pcie_ep__DOT__lst = 0U;
        }
        if ((((IData)(vlSelf->io_req_i) & (IData)(vlSelf->io_we_i)) 
             & (8U == (IData)(vlSelf->io_addr_i)))) {
            vlSelf->pcie_ep__DOT__ep_mbox = vlSelf->io_wdata_i;
            vlSelf->pcie_ep__DOT__host_pending = 0U;
        }
    } else {
        vlSelf->pcie_ep__DOT__ep_mbox = 0ULL;
        vlSelf->pcie_ep__DOT__count = 0ULL;
        __Vdly__pcie_ep__DOT__lst = 0U;
        vlSelf->pcie_ep__DOT__host_mbox = 0ULL;
        vlSelf->pcie_ep__DOT__host_pending = 0U;
        vlSelf->pcie_ep__DOT__rdata_q = 0ULL;
    }
    vlSelf->pcie_ep__DOT__lst = __Vdly__pcie_ep__DOT__lst;
    vlSelf->irq_o = vlSelf->pcie_ep__DOT__host_pending;
    vlSelf->m_req_o = (1U == (IData)(vlSelf->pcie_ep__DOT__lst));
    vlSelf->lnk_ready_o = 0U;
    vlSelf->lnk_rdata_o = 0ULL;
    if (((IData)(vlSelf->lnk_req_i) & (0x1000000U <= vlSelf->lnk_addr_i))) {
        vlSelf->lnk_ready_o = 1U;
        vlSelf->lnk_rdata_o = ((0U == (vlSelf->lnk_addr_i 
                                       - (IData)(0x1000000U)))
                                ? vlSelf->pcie_ep__DOT__host_mbox
                                : ((8U == (vlSelf->lnk_addr_i 
                                           - (IData)(0x1000000U)))
                                    ? vlSelf->pcie_ep__DOT__ep_mbox
                                    : ((0x10U == (vlSelf->lnk_addr_i 
                                                  - (IData)(0x1000000U)))
                                        ? (QData)((IData)(
                                                          (1U 
                                                           & (~ (IData)(vlSelf->pcie_ep__DOT__host_pending)))))
                                        : 0ULL)));
    } else if ((2U == (IData)(vlSelf->pcie_ep__DOT__lst))) {
        vlSelf->lnk_ready_o = 1U;
        vlSelf->lnk_rdata_o = vlSelf->pcie_ep__DOT__rdata_q;
    }
    vlSelf->io_rdata_o = 0ULL;
    vlSelf->io_rdata_o = ((0U == (IData)(vlSelf->io_addr_i))
                           ? vlSelf->pcie_ep__DOT__host_mbox
                           : ((8U == (IData)(vlSelf->io_addr_i))
                               ? vlSelf->pcie_ep__DOT__ep_mbox
                               : ((0x10U == (IData)(vlSelf->io_addr_i))
                                   ? (((QData)((IData)(
                                                       (0U 
                                                        != (IData)(vlSelf->pcie_ep__DOT__lst)))) 
                                       << 2U) | (QData)((IData)(
                                                                (((IData)(vlSelf->lnk_up_i) 
                                                                  << 1U) 
                                                                 | (IData)(vlSelf->pcie_ep__DOT__host_pending)))))
                                   : ((0x18U == (IData)(vlSelf->io_addr_i))
                                       ? vlSelf->pcie_ep__DOT__count
                                       : 0ULL))));
}

void Vpcie_ep___024root___eval_nba(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___eval_nba\n"); );
    // Body
    if ((1ULL & vlSelf->__VnbaTriggered.word(0U))) {
        Vpcie_ep___024root___nba_sequent__TOP__0(vlSelf);
    }
}

void Vpcie_ep___024root___eval_triggers__act(Vpcie_ep___024root* vlSelf);

bool Vpcie_ep___024root___eval_phase__act(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___eval_phase__act\n"); );
    // Init
    VlTriggerVec<1> __VpreTriggered;
    CData/*0:0*/ __VactExecute;
    // Body
    Vpcie_ep___024root___eval_triggers__act(vlSelf);
    __VactExecute = vlSelf->__VactTriggered.any();
    if (__VactExecute) {
        __VpreTriggered.andNot(vlSelf->__VactTriggered, vlSelf->__VnbaTriggered);
        vlSelf->__VnbaTriggered.thisOr(vlSelf->__VactTriggered);
        Vpcie_ep___024root___eval_act(vlSelf);
    }
    return (__VactExecute);
}

bool Vpcie_ep___024root___eval_phase__nba(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___eval_phase__nba\n"); );
    // Init
    CData/*0:0*/ __VnbaExecute;
    // Body
    __VnbaExecute = vlSelf->__VnbaTriggered.any();
    if (__VnbaExecute) {
        Vpcie_ep___024root___eval_nba(vlSelf);
        vlSelf->__VnbaTriggered.clear();
    }
    return (__VnbaExecute);
}

#ifdef VL_DEBUG
VL_ATTR_COLD void Vpcie_ep___024root___dump_triggers__ico(Vpcie_ep___024root* vlSelf);
#endif  // VL_DEBUG
#ifdef VL_DEBUG
VL_ATTR_COLD void Vpcie_ep___024root___dump_triggers__nba(Vpcie_ep___024root* vlSelf);
#endif  // VL_DEBUG
#ifdef VL_DEBUG
VL_ATTR_COLD void Vpcie_ep___024root___dump_triggers__act(Vpcie_ep___024root* vlSelf);
#endif  // VL_DEBUG

void Vpcie_ep___024root___eval(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___eval\n"); );
    // Init
    IData/*31:0*/ __VicoIterCount;
    CData/*0:0*/ __VicoContinue;
    IData/*31:0*/ __VnbaIterCount;
    CData/*0:0*/ __VnbaContinue;
    // Body
    __VicoIterCount = 0U;
    vlSelf->__VicoFirstIteration = 1U;
    __VicoContinue = 1U;
    while (__VicoContinue) {
        if (VL_UNLIKELY((0x64U < __VicoIterCount))) {
#ifdef VL_DEBUG
            Vpcie_ep___024root___dump_triggers__ico(vlSelf);
#endif
            VL_FATAL_MT("rtl/chip/pcie_ep.sv", 31, "", "Input combinational region did not converge.");
        }
        __VicoIterCount = ((IData)(1U) + __VicoIterCount);
        __VicoContinue = 0U;
        if (Vpcie_ep___024root___eval_phase__ico(vlSelf)) {
            __VicoContinue = 1U;
        }
        vlSelf->__VicoFirstIteration = 0U;
    }
    __VnbaIterCount = 0U;
    __VnbaContinue = 1U;
    while (__VnbaContinue) {
        if (VL_UNLIKELY((0x64U < __VnbaIterCount))) {
#ifdef VL_DEBUG
            Vpcie_ep___024root___dump_triggers__nba(vlSelf);
#endif
            VL_FATAL_MT("rtl/chip/pcie_ep.sv", 31, "", "NBA region did not converge.");
        }
        __VnbaIterCount = ((IData)(1U) + __VnbaIterCount);
        __VnbaContinue = 0U;
        vlSelf->__VactIterCount = 0U;
        vlSelf->__VactContinue = 1U;
        while (vlSelf->__VactContinue) {
            if (VL_UNLIKELY((0x64U < vlSelf->__VactIterCount))) {
#ifdef VL_DEBUG
                Vpcie_ep___024root___dump_triggers__act(vlSelf);
#endif
                VL_FATAL_MT("rtl/chip/pcie_ep.sv", 31, "", "Active region did not converge.");
            }
            vlSelf->__VactIterCount = ((IData)(1U) 
                                       + vlSelf->__VactIterCount);
            vlSelf->__VactContinue = 0U;
            if (Vpcie_ep___024root___eval_phase__act(vlSelf)) {
                vlSelf->__VactContinue = 1U;
            }
        }
        if (Vpcie_ep___024root___eval_phase__nba(vlSelf)) {
            __VnbaContinue = 1U;
        }
    }
}

#ifdef VL_DEBUG
void Vpcie_ep___024root___eval_debug_assertions(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___eval_debug_assertions\n"); );
    // Body
    if (VL_UNLIKELY((vlSelf->clk & 0xfeU))) {
        Verilated::overWidthError("clk");}
    if (VL_UNLIKELY((vlSelf->rst_n & 0xfeU))) {
        Verilated::overWidthError("rst_n");}
    if (VL_UNLIKELY((vlSelf->lnk_req_i & 0xfeU))) {
        Verilated::overWidthError("lnk_req_i");}
    if (VL_UNLIKELY((vlSelf->lnk_we_i & 0xfeU))) {
        Verilated::overWidthError("lnk_we_i");}
    if (VL_UNLIKELY((vlSelf->lnk_up_i & 0xfeU))) {
        Verilated::overWidthError("lnk_up_i");}
    if (VL_UNLIKELY((vlSelf->m_gnt_i & 0xfeU))) {
        Verilated::overWidthError("m_gnt_i");}
    if (VL_UNLIKELY((vlSelf->io_req_i & 0xfeU))) {
        Verilated::overWidthError("io_req_i");}
    if (VL_UNLIKELY((vlSelf->io_we_i & 0xfeU))) {
        Verilated::overWidthError("io_we_i");}
}
#endif  // VL_DEBUG
