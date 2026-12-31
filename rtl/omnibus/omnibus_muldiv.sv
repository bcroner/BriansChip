// RV64M: single-cycle multiply, 64-step restoring divide.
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
    logic signed [64:0]  ma, mb;
    logic signed [129:0] prod;
    always_comb begin
        ma   = {(f3 != 3'b011) && a[63], a};
        mb   = {(f3 == 3'b000 || f3 == 3'b001) && b[63], b};
        prod = ma * mb;
    end

    logic        dsigned, na, nb;
    logic [63:0] da, db, ua, ub;
    always_comb begin
        dsigned = !f3[0];
        if (is_w) begin
            da = dsigned ? {{32{a[31]}}, a[31:0]} : {32'd0, a[31:0]};
            db = dsigned ? {{32{b[31]}}, b[31:0]} : {32'd0, b[31:0]};
        end else begin da = a; db = b; end
        na = dsigned && da[63];
        nb = dsigned && db[63];
        ua = na ? -da : da;
        ub = nb ? -db : db;
    end

    logic        busy, fin;
    logic [5:0]  cnt;
    logic [63:0] quo, rem, dvs;
    logic [64:0] trial;
    assign trial = {rem, quo[63]} - {1'b0, dvs};

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy <= 1'b0; fin <= 1'b0; cnt <= 6'd0; quo <= 64'd0; rem <= 64'd0; dvs <= 64'd0;
        end else if (kill || !start) begin
            busy <= 1'b0; fin <= 1'b0;
        end else if (f3[2] && !busy && !fin) begin
            busy <= 1'b1; cnt <= 6'd63; quo <= ua; rem <= 64'd0; dvs <= ub;
        end else if (busy) begin
            if (trial[64]) begin rem <= {rem[62:0], quo[63]}; quo <= {quo[62:0], 1'b0}; end
            else           begin rem <= trial[63:0];          quo <= {quo[62:0], 1'b1}; end
            cnt <= cnt - 6'd1;
            if (cnt == 6'd0) begin busy <= 1'b0; fin <= 1'b1; end
        end
    end

    logic [63:0] q, r, full;
    always_comb begin
        q = (na != nb) ? -quo : quo;
        r = na ? -rem : rem;
        if (db == 64'd0) begin q = 64'hFFFF_FFFF_FFFF_FFFF; r = da; end
        case (f3)
            3'b000:  full = prod[63:0];
            3'b001, 3'b010, 3'b011: full = prod[127:64];
            3'b100, 3'b101: full = q;
            default: full = r;
        endcase
        result = is_w ? {{32{full[31]}}, full[31:0]} : full;
        done   = !f3[2] || fin;
    end
endmodule
