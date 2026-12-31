// Verilated -*- C++ -*-
// DESCRIPTION: Verilator output: Primary model header
//
// This header should be included by all source files instantiating the design.
// The class here is then constructed to instantiate the design.
// See the Verilator manual for examples.

#ifndef VERILATED_VPCIE_EP_H_
#define VERILATED_VPCIE_EP_H_  // guard

#include "verilated.h"

class Vpcie_ep__Syms;
class Vpcie_ep___024root;

// This class is the main interface to the Verilated model
class alignas(VL_CACHE_LINE_BYTES) Vpcie_ep VL_NOT_FINAL : public VerilatedModel {
  private:
    // Symbol table holding complete model state (owned by this class)
    Vpcie_ep__Syms* const vlSymsp;

  public:

    // PORTS
    // The application code writes and reads these signals to
    // propagate new values into/out from the Verilated model.
    VL_IN8(&clk,0,0);
    VL_IN8(&rst_n,0,0);
    VL_IN8(&lnk_req_i,0,0);
    VL_IN8(&lnk_we_i,0,0);
    VL_IN8(&lnk_wmask_i,7,0);
    VL_OUT8(&lnk_ready_o,0,0);
    VL_IN8(&lnk_up_i,0,0);
    VL_OUT8(&m_req_o,0,0);
    VL_OUT8(&m_we_o,0,0);
    VL_OUT8(&m_line_o,0,0);
    VL_OUT8(&m_wmask_o,7,0);
    VL_IN8(&m_gnt_i,0,0);
    VL_IN8(&io_req_i,0,0);
    VL_IN8(&io_we_i,0,0);
    VL_IN8(&io_addr_i,7,0);
    VL_OUT8(&irq_o,0,0);
    VL_IN(&lnk_addr_i,31,0);
    VL_IN64(&lnk_wdata_i,63,0);
    VL_OUT64(&lnk_rdata_o,63,0);
    VL_OUT64(&m_addr_o,63,0);
    VL_OUT64(&m_wdata_o,63,0);
    VL_IN64(&m_rdata_i,63,0);
    VL_IN64(&io_wdata_i,63,0);
    VL_OUT64(&io_rdata_o,63,0);

    // CELLS
    // Public to allow access to /* verilator public */ items.
    // Otherwise the application code can consider these internals.

    // Root instance pointer to allow access to model internals,
    // including inlined /* verilator public_flat_* */ items.
    Vpcie_ep___024root* const rootp;

    // CONSTRUCTORS
    /// Construct the model; called by application code
    /// If contextp is null, then the model will use the default global context
    /// If name is "", then makes a wrapper with a
    /// single model invisible with respect to DPI scope names.
    explicit Vpcie_ep(VerilatedContext* contextp, const char* name = "TOP");
    explicit Vpcie_ep(const char* name = "TOP");
    /// Destroy the model; called (often implicitly) by application code
    virtual ~Vpcie_ep();
  private:
    VL_UNCOPYABLE(Vpcie_ep);  ///< Copying not allowed

  public:
    // API METHODS
    /// Evaluate the model.  Application must call when inputs change.
    void eval() { eval_step(); }
    /// Evaluate when calling multiple units/models per time step.
    void eval_step();
    /// Evaluate at end of a timestep for tracing, when using eval_step().
    /// Application must call after all eval() and before time changes.
    void eval_end_step() {}
    /// Simulation complete, run final blocks.  Application must call on completion.
    void final();
    /// Are there scheduled events to handle?
    bool eventsPending();
    /// Returns time at next time slot. Aborts if !eventsPending()
    uint64_t nextTimeSlot();
    /// Trace signals in the model; called by application code
    void trace(VerilatedVcdC* tfp, int levels, int options = 0);
    /// Retrieve name of this model instance (as passed to constructor).
    const char* name() const;

    // Abstract methods from VerilatedModel
    const char* hierName() const override final;
    const char* modelName() const override final;
    unsigned threads() const override final;
    /// Prepare for cloning the model at the process level (e.g. fork in Linux)
    /// Release necessary resources. Called before cloning.
    void prepareClone() const;
    /// Re-init after cloning the model at the process level (e.g. fork in Linux)
    /// Re-allocate necessary resources. Called after cloning.
    void atClone() const;
};

#endif  // guard
