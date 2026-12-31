// Verilated -*- C++ -*-
// DESCRIPTION: Verilator output: Design implementation internals
// See Vpcie_ep.h for the primary calling header

#include "Vpcie_ep__pch.h"
#include "Vpcie_ep___024root.h"

VL_ATTR_COLD void Vpcie_ep___024root___eval_static(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___eval_static\n"); );
}

VL_ATTR_COLD void Vpcie_ep___024root___eval_initial__TOP(Vpcie_ep___024root* vlSelf);

VL_ATTR_COLD void Vpcie_ep___024root___eval_initial(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___eval_initial\n"); );
    // Body
    Vpcie_ep___024root___eval_initial__TOP(vlSelf);
    vlSelf->__Vtrigprevexpr___TOP__clk__0 = vlSelf->clk;
    vlSelf->__Vtrigprevexpr___TOP__rst_n__0 = vlSelf->rst_n;
}

VL_ATTR_COLD void Vpcie_ep___024root___eval_initial__TOP(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___eval_initial__TOP\n"); );
    // Body
    vlSelf->m_line_o = 0U;
}

VL_ATTR_COLD void Vpcie_ep___024root___eval_final(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___eval_final\n"); );
}

#ifdef VL_DEBUG
VL_ATTR_COLD void Vpcie_ep___024root___dump_triggers__stl(Vpcie_ep___024root* vlSelf);
#endif  // VL_DEBUG
VL_ATTR_COLD bool Vpcie_ep___024root___eval_phase__stl(Vpcie_ep___024root* vlSelf);

VL_ATTR_COLD void Vpcie_ep___024root___eval_settle(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___eval_settle\n"); );
    // Init
    IData/*31:0*/ __VstlIterCount;
    CData/*0:0*/ __VstlContinue;
    // Body
    __VstlIterCount = 0U;
    vlSelf->__VstlFirstIteration = 1U;
    __VstlContinue = 1U;
    while (__VstlContinue) {
        if (VL_UNLIKELY((0x64U < __VstlIterCount))) {
#ifdef VL_DEBUG
            Vpcie_ep___024root___dump_triggers__stl(vlSelf);
#endif
            VL_FATAL_MT("rtl/chip/pcie_ep.sv", 31, "", "Settle region did not converge.");
        }
        __VstlIterCount = ((IData)(1U) + __VstlIterCount);
        __VstlContinue = 0U;
        if (Vpcie_ep___024root___eval_phase__stl(vlSelf)) {
            __VstlContinue = 1U;
        }
        vlSelf->__VstlFirstIteration = 0U;
    }
}

#ifdef VL_DEBUG
VL_ATTR_COLD void Vpcie_ep___024root___dump_triggers__stl(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___dump_triggers__stl\n"); );
    // Body
    if ((1U & (~ (IData)(vlSelf->__VstlTriggered.any())))) {
        VL_DBG_MSGF("         No triggers active\n");
    }
    if ((1ULL & vlSelf->__VstlTriggered.word(0U))) {
        VL_DBG_MSGF("         'stl' region trigger index 0 is active: Internal 'stl' trigger - first iteration\n");
    }
}
#endif  // VL_DEBUG

VL_ATTR_COLD void Vpcie_ep___024root___stl_sequent__TOP__0(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___stl_sequent__TOP__0\n"); );
    // Body
    vlSelf->m_we_o = vlSelf->lnk_we_i;
    vlSelf->m_addr_o = (0x80000000ULL + (QData)((IData)(vlSelf->lnk_addr_i)));
    vlSelf->m_wdata_o = vlSelf->lnk_wdata_i;
    vlSelf->m_req_o = (1U == (IData)(vlSelf->pcie_ep__DOT__lst));
    vlSelf->irq_o = vlSelf->pcie_ep__DOT__host_pending;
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

VL_ATTR_COLD void Vpcie_ep___024root___eval_stl(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___eval_stl\n"); );
    // Body
    if ((1ULL & vlSelf->__VstlTriggered.word(0U))) {
        Vpcie_ep___024root___stl_sequent__TOP__0(vlSelf);
    }
}

VL_ATTR_COLD void Vpcie_ep___024root___eval_triggers__stl(Vpcie_ep___024root* vlSelf);

VL_ATTR_COLD bool Vpcie_ep___024root___eval_phase__stl(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___eval_phase__stl\n"); );
    // Init
    CData/*0:0*/ __VstlExecute;
    // Body
    Vpcie_ep___024root___eval_triggers__stl(vlSelf);
    __VstlExecute = vlSelf->__VstlTriggered.any();
    if (__VstlExecute) {
        Vpcie_ep___024root___eval_stl(vlSelf);
    }
    return (__VstlExecute);
}

#ifdef VL_DEBUG
VL_ATTR_COLD void Vpcie_ep___024root___dump_triggers__ico(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___dump_triggers__ico\n"); );
    // Body
    if ((1U & (~ (IData)(vlSelf->__VicoTriggered.any())))) {
        VL_DBG_MSGF("         No triggers active\n");
    }
    if ((1ULL & vlSelf->__VicoTriggered.word(0U))) {
        VL_DBG_MSGF("         'ico' region trigger index 0 is active: Internal 'ico' trigger - first iteration\n");
    }
}
#endif  // VL_DEBUG

#ifdef VL_DEBUG
VL_ATTR_COLD void Vpcie_ep___024root___dump_triggers__act(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___dump_triggers__act\n"); );
    // Body
    if ((1U & (~ (IData)(vlSelf->__VactTriggered.any())))) {
        VL_DBG_MSGF("         No triggers active\n");
    }
    if ((1ULL & vlSelf->__VactTriggered.word(0U))) {
        VL_DBG_MSGF("         'act' region trigger index 0 is active: @(posedge clk or negedge rst_n)\n");
    }
}
#endif  // VL_DEBUG

#ifdef VL_DEBUG
VL_ATTR_COLD void Vpcie_ep___024root___dump_triggers__nba(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___dump_triggers__nba\n"); );
    // Body
    if ((1U & (~ (IData)(vlSelf->__VnbaTriggered.any())))) {
        VL_DBG_MSGF("         No triggers active\n");
    }
    if ((1ULL & vlSelf->__VnbaTriggered.word(0U))) {
        VL_DBG_MSGF("         'nba' region trigger index 0 is active: @(posedge clk or negedge rst_n)\n");
    }
}
#endif  // VL_DEBUG

VL_ATTR_COLD void Vpcie_ep___024root___ctor_var_reset(Vpcie_ep___024root* vlSelf) {
    if (false && vlSelf) {}  // Prevent unused
    Vpcie_ep__Syms* const __restrict vlSymsp VL_ATTR_UNUSED = vlSelf->vlSymsp;
    VL_DEBUG_IF(VL_DBG_MSGF("+    Vpcie_ep___024root___ctor_var_reset\n"); );
    // Body
    vlSelf->clk = VL_RAND_RESET_I(1);
    vlSelf->rst_n = VL_RAND_RESET_I(1);
    vlSelf->lnk_req_i = VL_RAND_RESET_I(1);
    vlSelf->lnk_we_i = VL_RAND_RESET_I(1);
    vlSelf->lnk_addr_i = VL_RAND_RESET_I(32);
    vlSelf->lnk_wdata_i = VL_RAND_RESET_Q(64);
    vlSelf->lnk_wmask_i = VL_RAND_RESET_I(8);
    vlSelf->lnk_ready_o = VL_RAND_RESET_I(1);
    vlSelf->lnk_rdata_o = VL_RAND_RESET_Q(64);
    vlSelf->lnk_up_i = VL_RAND_RESET_I(1);
    vlSelf->m_req_o = VL_RAND_RESET_I(1);
    vlSelf->m_we_o = VL_RAND_RESET_I(1);
    vlSelf->m_line_o = VL_RAND_RESET_I(1);
    vlSelf->m_addr_o = VL_RAND_RESET_Q(64);
    vlSelf->m_wdata_o = VL_RAND_RESET_Q(64);
    vlSelf->m_wmask_o = VL_RAND_RESET_I(8);
    vlSelf->m_gnt_i = VL_RAND_RESET_I(1);
    vlSelf->m_rdata_i = VL_RAND_RESET_Q(64);
    vlSelf->io_req_i = VL_RAND_RESET_I(1);
    vlSelf->io_we_i = VL_RAND_RESET_I(1);
    vlSelf->io_addr_i = VL_RAND_RESET_I(8);
    vlSelf->io_wdata_i = VL_RAND_RESET_Q(64);
    vlSelf->io_rdata_o = VL_RAND_RESET_Q(64);
    vlSelf->irq_o = VL_RAND_RESET_I(1);
    vlSelf->pcie_ep__DOT__host_mbox = VL_RAND_RESET_Q(64);
    vlSelf->pcie_ep__DOT__ep_mbox = VL_RAND_RESET_Q(64);
    vlSelf->pcie_ep__DOT__count = VL_RAND_RESET_Q(64);
    vlSelf->pcie_ep__DOT__host_pending = VL_RAND_RESET_I(1);
    vlSelf->pcie_ep__DOT__lst = VL_RAND_RESET_I(2);
    vlSelf->pcie_ep__DOT__rdata_q = VL_RAND_RESET_Q(64);
    vlSelf->__Vtrigprevexpr___TOP__clk__0 = VL_RAND_RESET_I(1);
    vlSelf->__Vtrigprevexpr___TOP__rst_n__0 = VL_RAND_RESET_I(1);
}
