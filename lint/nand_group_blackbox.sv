/* verilator lint_off DECLFILENAME */
// Black box of nand_group (same ports) for `make lint-full`: the chip-level
// logic is linted at full size (256 groups, 128 HBM channels, 16 DMA
// channels) while each group stays a box. The group itself is linted at its
// full 256 units in BriansArch (and here, small, by `make lint`).
/* verilator lint_off UNUSEDSIGNAL */
/* verilator lint_off UNUSEDPARAM */
module nand_group #(
    parameter int unsigned UNITS = 256,
    parameter int unsigned GATES = 256,
    parameter int unsigned P     = 128,
    parameter int unsigned D     = 32,
    parameter int unsigned SH    = 512,
    parameter int unsigned HIER  = 0,
    parameter int unsigned HE    = 12
)(
    input  logic        clk,
    input  logic        rst_n,
    input  logic        cfg_we,
    input  logic [31:0] cfg_addr,
    input  logic [31:0] cfg_data,
    input  logic [15:0] cfg_pid,
    input  logic [31:0] rd_addr,
    output logic [31:0] rd_data,
    output logic        done,
    output logic [15:0] pid
);
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) begin rd_data <= '0; done <= 1'b0; pid <= '0; end
        else begin rd_data <= cfg_data ^ rd_addr ^ cfg_addr; done <= cfg_we; pid <= cfg_pid; end
endmodule : nand_group
/* verilator lint_on UNUSEDPARAM */
/* verilator lint_on UNUSEDSIGNAL */
