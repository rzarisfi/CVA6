/*
 *  L1 Data Cache Stream Detector (4-Entry Sequential Stride Tracker)
 *  Course Project: Advanced Microprocessors — OpenHW CVA6 (HPDcache)
 *
 *  Detects sequential (+1 / -1 cache-line) streaming access patterns with low
 *  reuse probability and asserts `stream_bypass_o` so HPDcache bypasses the
 *  cache (via `hpdcache_req_pma_o.uncacheable`) without polluting useful lines.
 *  Disabled cleanly whenever `csr_override_i` is asserted.
 */
module hpdcache_stream_detector #(
    parameter int unsigned LINE_ADDR_WIDTH = 30,
    parameter int unsigned NUM_ENTRIES     = 4
) (
    input  logic                       clk_i,
    input  logic                       rst_ni,
    input  logic                       csr_override_i,
    input  logic                       req_valid_i,
    input  logic [LINE_ADDR_WIDTH-1:0] line_addr_i,
    output logic                       stream_bypass_o
);

    localparam int unsigned PTR_W = $clog2(NUM_ENTRIES);

    logic [NUM_ENTRIES-1:0]                       valid_q;
    logic [NUM_ENTRIES-1:0][LINE_ADDR_WIDTH-1:0]  last_line_q;
    logic [NUM_ENTRIES-1:0][1:0]                  conf_q;
    logic [PTR_W-1:0]                             rr_ptr_q;

    //  Combinational lookup across the 4-entry stream table
    logic [NUM_ENTRIES-1:0] same_hit;
    logic [NUM_ENTRIES-1:0] stride_hit;
    logic                   any_same_hit;
    logic                   any_stride_hit;
    logic                   stream_match;

    always_comb begin : stream_lookup_comb
        same_hit     = '0;
        stride_hit   = '0;
        stream_match = 1'b0;

        for (int i = 0; i < NUM_ENTRIES; i++) begin
            if (valid_q[i]) begin
                if (line_addr_i == last_line_q[i]) begin
                    same_hit[i] = 1'b1;
                    if (conf_q[i] == 2'd3) begin
                        stream_match = 1'b1;
                    end
                end else if ((line_addr_i == (last_line_q[i] + LINE_ADDR_WIDTH'(1))) ||
                             (line_addr_i == (last_line_q[i] - LINE_ADDR_WIDTH'(1)))) begin
                    stride_hit[i] = 1'b1;
                    //  Assert bypass once 3 consecutive +1/-1 line steps are seen (conf 2->3 or 3)
                    if (conf_q[i] >= 2'd2) begin
                        stream_match = 1'b1;
                    end
                end
            end
        end
    end

    assign any_same_hit    = |same_hit;
    assign any_stride_hit  = |stride_hit;
    assign stream_bypass_o = req_valid_i & (~csr_override_i) & stream_match;

    //  Sequential stream table update
    always_ff @(posedge clk_i or negedge rst_ni) begin : stream_table_ff
        if (!rst_ni) begin
            valid_q     <= '0;
            last_line_q <= '0;
            conf_q      <= '0;
            rr_ptr_q    <= '0;
        end else if (csr_override_i) begin
            valid_q  <= '0;
            conf_q   <= '0;
            rr_ptr_q <= '0;
        end else if (req_valid_i) begin
            if (any_same_hit) begin
                //  Another word inside the same 16B cache line: keep confidence unchanged
            end else if (any_stride_hit) begin
                for (int i = 0; i < NUM_ENTRIES; i++) begin
                    if (stride_hit[i]) begin
                        last_line_q[i] <= line_addr_i;
                        if (conf_q[i] != 2'd3) begin
                            conf_q[i] <= conf_q[i] + 2'd1;
                        end
                    end
                end
            end else begin
                //  Allocate new entry using simple Round-Robin replacement
                valid_q[rr_ptr_q]     <= 1'b1;
                last_line_q[rr_ptr_q] <= line_addr_i;
                conf_q[rr_ptr_q]      <= 2'd0;
                rr_ptr_q              <= rr_ptr_q + PTR_W'(1);
            end
        end
    end

endmodule