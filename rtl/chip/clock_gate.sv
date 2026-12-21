// Integrated clock gate (latch + AND), the behavioral form of a standard-cell
// ICG: the enable is captured while the clock is low, so the gated clock
// never glitches. A synthesis flow maps this to the library's ICG cell.
module clock_gate (
    input  logic clk,
    input  logic en,
    output logic gclk
);
    logic en_l;
    /* verilator lint_off LATCH */
    always_latch if (!clk) en_l = en;
    /* verilator lint_on LATCH */
    assign gclk = clk & en_l;
endmodule : clock_gate
