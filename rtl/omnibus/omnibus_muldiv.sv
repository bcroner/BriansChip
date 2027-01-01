// RV64M. Multiply: three steps after the operands are latched (four 33 x 33-bit partial products,
// their sum, the result). Divide: 64-step restoring.
module omnibus_muldiv (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        start,       // held while the instruction is in EX
    input  logic        kill,
    input  logic [2:0]  f3,
    input  logic        is_w,
    input  logic [63:0] a,
    input  logic [63:0] b,
    output logic        done,
    output logic [63:0] result
);
    typedef enum logic [2:0] { M_IDLE, M_PREP, M_MUL, M_SUM, M_DIV, M_FIX, M_DONE } state_t;
    state_t      st;
    logic [5:0]  cnt;
    logic [63:0] da, db, quo, rem, dvs;
    logic        na, nb;
    logic [64:0] trial;
    logic signed [64:0]  ma, mb;
    logic signed [65:0]  p_ll, p_lh, p_hl, p_hh;
    logic [63:0] full;
    assign trial = {rem, quo[63]} - {1'b0, dvs};
    assign done  = (st == M_DONE);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= M_IDLE; cnt <= 6'd0; da <= 64'd0; db <= 64'd0; quo <= 64'd0; rem <= 64'd0; dvs <= 64'd0; na <= 1'b0; nb <= 1'b0;
            ma <= '0; mb <= '0; p_ll <= '0; p_lh <= '0; p_hl <= '0; p_hh <= '0; result <= 64'd0;
        end else if (kill || !start) st <= M_IDLE;
        else case (st)
            M_IDLE: begin
                st <= f3[2] ? M_PREP : M_MUL;
                ma <= {(f3 != 3'b011) && a[63], a};
                mb <= {(f3 == 3'b000 || f3 == 3'b001) && b[63], b};
                if (is_w) begin
                    da <= {{32{!f3[0] && a[31]}}, a[31:0]};
                    db <= {{32{!f3[0] && b[31]}}, b[31:0]};
                    na <= !f3[0] && a[31]; nb <= !f3[0] && b[31];
                end else begin
                    da <= a; db <= b; na <= !f3[0] && a[63]; nb <= !f3[0] && b[63];
                end
            end
            M_MUL: begin                                  // operand = signed high part * 2^32 + unsigned low part
                p_ll <= $signed({1'b0, ma[31:0]}) * $signed({1'b0, mb[31:0]});
                p_lh <= $signed({1'b0, ma[31:0]}) * $signed(mb[64:32]);
                p_hl <= $signed(ma[64:32]) * $signed({1'b0, mb[31:0]});
                p_hh <= $signed(ma[64:32]) * $signed(mb[64:32]);
                st <= M_SUM;
            end
            M_PREP: begin
                quo <= na ? -da : da; dvs <= nb ? -db : db; rem <= 64'd0; cnt <= 6'd63; st <= M_DIV;
            end
            M_DIV: begin
                if (trial[64]) begin rem <= {rem[62:0], quo[63]}; quo <= {quo[62:0], 1'b0}; end
                else           begin rem <= trial[63:0];          quo <= {quo[62:0], 1'b1}; end
                cnt <= cnt - 6'd1;
                if (cnt == 6'd0) st <= M_FIX;
            end
            M_SUM, M_FIX: begin result <= is_w ? {{32{full[31]}}, full[31:0]} : full; st <= M_DONE; end
            default: ;
        endcase
    end

    logic [127:0] prod;
    always_comb begin
        prod = {p_hh[63:0], p_ll[63:0]} + {{30{p_lh[65]}}, p_lh, 32'd0} + {{30{p_hl[65]}}, p_hl, 32'd0};
        case (f3)
            3'b000:                 full = prod[63:0];
            3'b001, 3'b010, 3'b011: full = prod[127:64];
            3'b100, 3'b101:         full = (db == 64'd0) ? 64'hFFFF_FFFF_FFFF_FFFF : (na != nb) ? -quo : quo;
            default:                full = (db == 64'd0) ? da : na ? -rem : rem;
        endcase
    end
endmodule
