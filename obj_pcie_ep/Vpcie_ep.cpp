// Verilated -*- C++ -*-
// DESCRIPTION: Verilator output: Model implementation (design independent parts)

#include "Vpcie_ep__pch.h"

//============================================================
// Constructors

Vpcie_ep::Vpcie_ep(VerilatedContext* _vcontextp__, const char* _vcname__)
    : VerilatedModel{*_vcontextp__}
    , vlSymsp{new Vpcie_ep__Syms(contextp(), _vcname__, this)}
    , clk{vlSymsp->TOP.clk}
    , rst_n{vlSymsp->TOP.rst_n}
    , lnk_req_i{vlSymsp->TOP.lnk_req_i}
    , lnk_we_i{vlSymsp->TOP.lnk_we_i}
    , lnk_wmask_i{vlSymsp->TOP.lnk_wmask_i}
    , lnk_ready_o{vlSymsp->TOP.lnk_ready_o}
    , lnk_up_i{vlSymsp->TOP.lnk_up_i}
    , m_req_o{vlSymsp->TOP.m_req_o}
    , m_we_o{vlSymsp->TOP.m_we_o}
    , m_line_o{vlSymsp->TOP.m_line_o}
    , m_wmask_o{vlSymsp->TOP.m_wmask_o}
    , m_gnt_i{vlSymsp->TOP.m_gnt_i}
    , io_req_i{vlSymsp->TOP.io_req_i}
    , io_we_i{vlSymsp->TOP.io_we_i}
    , io_addr_i{vlSymsp->TOP.io_addr_i}
    , irq_o{vlSymsp->TOP.irq_o}
    , lnk_addr_i{vlSymsp->TOP.lnk_addr_i}
    , lnk_wdata_i{vlSymsp->TOP.lnk_wdata_i}
    , lnk_rdata_o{vlSymsp->TOP.lnk_rdata_o}
    , m_addr_o{vlSymsp->TOP.m_addr_o}
    , m_wdata_o{vlSymsp->TOP.m_wdata_o}
    , m_rdata_i{vlSymsp->TOP.m_rdata_i}
    , io_wdata_i{vlSymsp->TOP.io_wdata_i}
    , io_rdata_o{vlSymsp->TOP.io_rdata_o}
    , rootp{&(vlSymsp->TOP)}
{
    // Register model with the context
    contextp()->addModel(this);
}

Vpcie_ep::Vpcie_ep(const char* _vcname__)
    : Vpcie_ep(Verilated::threadContextp(), _vcname__)
{
}

//============================================================
// Destructor

Vpcie_ep::~Vpcie_ep() {
    delete vlSymsp;
}

//============================================================
// Evaluation function

#ifdef VL_DEBUG
void Vpcie_ep___024root___eval_debug_assertions(Vpcie_ep___024root* vlSelf);
#endif  // VL_DEBUG
void Vpcie_ep___024root___eval_static(Vpcie_ep___024root* vlSelf);
void Vpcie_ep___024root___eval_initial(Vpcie_ep___024root* vlSelf);
void Vpcie_ep___024root___eval_settle(Vpcie_ep___024root* vlSelf);
void Vpcie_ep___024root___eval(Vpcie_ep___024root* vlSelf);

void Vpcie_ep::eval_step() {
    VL_DEBUG_IF(VL_DBG_MSGF("+++++TOP Evaluate Vpcie_ep::eval_step\n"); );
#ifdef VL_DEBUG
    // Debug assertions
    Vpcie_ep___024root___eval_debug_assertions(&(vlSymsp->TOP));
#endif  // VL_DEBUG
    vlSymsp->__Vm_deleter.deleteAll();
    if (VL_UNLIKELY(!vlSymsp->__Vm_didInit)) {
        vlSymsp->__Vm_didInit = true;
        VL_DEBUG_IF(VL_DBG_MSGF("+ Initial\n"););
        Vpcie_ep___024root___eval_static(&(vlSymsp->TOP));
        Vpcie_ep___024root___eval_initial(&(vlSymsp->TOP));
        Vpcie_ep___024root___eval_settle(&(vlSymsp->TOP));
    }
    VL_DEBUG_IF(VL_DBG_MSGF("+ Eval\n"););
    Vpcie_ep___024root___eval(&(vlSymsp->TOP));
    // Evaluate cleanup
    Verilated::endOfEval(vlSymsp->__Vm_evalMsgQp);
}

//============================================================
// Events and timing
bool Vpcie_ep::eventsPending() { return false; }

uint64_t Vpcie_ep::nextTimeSlot() {
    VL_FATAL_MT(__FILE__, __LINE__, "", "%Error: No delays in the design");
    return 0;
}

//============================================================
// Utilities

const char* Vpcie_ep::name() const {
    return vlSymsp->name();
}

//============================================================
// Invoke final blocks

void Vpcie_ep___024root___eval_final(Vpcie_ep___024root* vlSelf);

VL_ATTR_COLD void Vpcie_ep::final() {
    Vpcie_ep___024root___eval_final(&(vlSymsp->TOP));
}

//============================================================
// Implementations of abstract methods from VerilatedModel

const char* Vpcie_ep::hierName() const { return vlSymsp->name(); }
const char* Vpcie_ep::modelName() const { return "Vpcie_ep"; }
unsigned Vpcie_ep::threads() const { return 1; }
void Vpcie_ep::prepareClone() const { contextp()->prepareClone(); }
void Vpcie_ep::atClone() const {
    contextp()->threadPoolpOnClone();
}

//============================================================
// Trace configuration

VL_ATTR_COLD void Vpcie_ep::trace(VerilatedVcdC* tfp, int levels, int options) {
    vl_fatal(__FILE__, __LINE__, __FILE__,"'Vpcie_ep::trace()' called on model that was Verilated without --trace option");
}
