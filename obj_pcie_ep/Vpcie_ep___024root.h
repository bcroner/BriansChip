// Verilated -*- C++ -*-
// DESCRIPTION: Verilator output: Design internal header
// See Vpcie_ep.h for the primary calling header

#ifndef VERILATED_VPCIE_EP___024ROOT_H_
#define VERILATED_VPCIE_EP___024ROOT_H_  // guard

#include "verilated.h"


class Vpcie_ep__Syms;

class alignas(VL_CACHE_LINE_BYTES) Vpcie_ep___024root final : public VerilatedModule {
  public:

    // DESIGN SPECIFIC STATE
    VL_IN8(clk,0,0);
    VL_IN8(rst_n,0,0);
    VL_IN8(lnk_req_i,0,0);
    VL_IN8(lnk_we_i,0,0);
    VL_IN8(lnk_wmask_i,7,0);
    VL_OUT8(lnk_ready_o,0,0);
    VL_IN8(lnk_up_i,0,0);
    VL_OUT8(m_req_o,0,0);
    VL_OUT8(m_we_o,0,0);
    VL_OUT8(m_line_o,0,0);
    VL_OUT8(m_wmask_o,7,0);
    VL_IN8(m_gnt_i,0,0);
    VL_IN8(io_req_i,0,0);
    VL_IN8(io_we_i,0,0);
    VL_IN8(io_addr_i,7,0);
    VL_OUT8(irq_o,0,0);
    CData/*0:0*/ pcie_ep__DOT__host_pending;
    CData/*1:0*/ pcie_ep__DOT__lst;
    CData/*0:0*/ __VstlFirstIteration;
    CData/*0:0*/ __VicoFirstIteration;
    CData/*0:0*/ __Vtrigprevexpr___TOP__clk__0;
    CData/*0:0*/ __Vtrigprevexpr___TOP__rst_n__0;
    CData/*0:0*/ __VactContinue;
    VL_IN(lnk_addr_i,31,0);
    IData/*31:0*/ __VactIterCount;
    VL_IN64(lnk_wdata_i,63,0);
    VL_OUT64(lnk_rdata_o,63,0);
    VL_OUT64(m_addr_o,63,0);
    VL_OUT64(m_wdata_o,63,0);
    VL_IN64(m_rdata_i,63,0);
    VL_IN64(io_wdata_i,63,0);
    VL_OUT64(io_rdata_o,63,0);
    QData/*63:0*/ pcie_ep__DOT__host_mbox;
    QData/*63:0*/ pcie_ep__DOT__ep_mbox;
    QData/*63:0*/ pcie_ep__DOT__count;
    QData/*63:0*/ pcie_ep__DOT__rdata_q;
    VlTriggerVec<1> __VstlTriggered;
    VlTriggerVec<1> __VicoTriggered;
    VlTriggerVec<1> __VactTriggered;
    VlTriggerVec<1> __VnbaTriggered;

    // INTERNAL VARIABLES
    Vpcie_ep__Syms* const vlSymsp;

    // CONSTRUCTORS
    Vpcie_ep___024root(Vpcie_ep__Syms* symsp, const char* v__name);
    ~Vpcie_ep___024root();
    VL_UNCOPYABLE(Vpcie_ep___024root);

    // INTERNAL METHODS
    void __Vconfigure(bool first);
};


#endif  // guard
