/*
 *  Adaptive L1 Data Cache Victim Selection (PLRU / BIP with Set Dueling)
 *  Course Project: Advanced Microprocessors — OpenHW CVA6 (HPDcache)
 *
 *  Features:
 *    - Static baseline: Bit-PLRU (compatible with hpdcache_victim_plru)
 *    - Thrash-resistant policy: BIP (31/32 LRU insertion, 1/32 MRU via simple counter)
 *    - Set Dueling: 8 LRU Leader Sets, 8 BIP Leader Sets, 240 Follower Sets (for 256 sets)
 *    - Saturating PSEL counter (default 10-bit, init 512)
 *    - Parametric instruction-count Epoch controller with 2-Epoch Hysteresis
 *    - CSR Override input to force immediate fallback to static PLRU baseline
 */
module hpdcache_victim_adaptive
import hpdcache_pkg::*;
#(
    parameter hpdcache_cfg_t HPDcacheCfg       = '0,
`ifdef ADAPT_EPOCH_LEN
    parameter int unsigned   EPOCH_LEN         = `ADAPT_EPOCH_LEN,
`else
    parameter int unsigned   EPOCH_LEN         = 100000,
`endif
    parameter int unsigned   PSEL_WIDTH        = 10,
    parameter int unsigned   BIP_THROTTLE_BITS = 5,

    localparam type set_t        = logic [$clog2(HPDcacheCfg.u.sets)-1:0],
    localparam type way_vector_t = logic [HPDcacheCfg.u.ways-1:0]
)
(
    input  logic                  clk_i,
    input  logic                  rst_ni,

    //  Victim policy update interface
    input  logic                  updt_i,
    input  logic                  updt_is_refill_i,
    input  set_t                  updt_set_i,
    input  way_vector_t           updt_way_i,

    //  Adaptive Epoch & CSR control interface
    input  logic [3:0]            inst_ret_cnt_i,
    input  logic                  csr_override_i,

    //  Victim selection interface
    input  logic                  sel_victim_i, /* unused */
    input  way_vector_t           sel_dir_valid_i,
    input  way_vector_t           sel_dir_wback_i,
    input  way_vector_t           sel_dir_dirty_i,
    input  way_vector_t           sel_dir_fetch_i,
    input  set_t                  sel_victim_set_i,
    output way_vector_t           sel_victim_way_o
);

    //  -----------------------------------------------------------------------
    //  Constants & Internal Registers
    //  -----------------------------------------------------------------------
    localparam logic [PSEL_WIDTH-1:0] PSEL_INIT = {1'b1, {(PSEL_WIDTH-1){1'b0}}}; // 512
    localparam logic [PSEL_WIDTH-1:0] PSEL_MAX  = {PSEL_WIDTH{1'b1}};             // 1023
    localparam logic [PSEL_WIDTH-1:0] PSEL_MIN  = {PSEL_WIDTH{1'b0}};             // 0

    //  Bit-PLRU state array (1 bit per way per set: 1 = MRU, 0 = LRU)
    way_vector_t [HPDcacheCfg.u.sets-1:0] plru_q, plru_d;

    //  Adaptive policy state registers (visible in Surfer waveforms)
    logic [PSEL_WIDTH-1:0]        psel_q;
    logic [BIP_THROTTLE_BITS-1:0] bip_cnt_q;
    logic [31:0]                  epoch_cnt_q;
    logic                         active_policy_q; // 0 = PLRU, 1 = BIP
    logic                         streak_q;        // 2-epoch hysteresis counter (0 or 1)
    //  Refill-side 4-entry Stream Detector + 1-entry intra-line hit suppressor
    logic [3:0] st_valid_q; set_t [3:0] st_last_set_q; logic [3:0][1:0] st_conf_q; logic [3:0] st_dir_q;
    logic [1:0] st_rr_q; logic last_st_valid_q; set_t last_st_set_q; way_vector_t last_st_way_q;

    //  -----------------------------------------------------------------------
    //  1. Victim Way Selection (Unchanged 4-priority Bit-PLRU selection)
    //  -----------------------------------------------------------------------
    logic        unused_available, plru_available, clean_available, dirty_available;
    way_vector_t unused_ways, plru_ways, clean_ways, dirty_ways;
    way_vector_t unused_victim_way, plru_victim_way, clean_victim_way, dirty_victim_way;

    assign unused_ways = ~sel_dir_fetch_i & ~sel_dir_valid_i;
    assign plru_ways   = ~sel_dir_fetch_i &  sel_dir_valid_i & ~plru_q[sel_victim_set_i];
    assign clean_ways  = ~sel_dir_fetch_i &  sel_dir_valid_i & ~sel_dir_dirty_i;
    assign dirty_ways  = ~sel_dir_fetch_i &  sel_dir_valid_i &  sel_dir_dirty_i;

    hpdcache_prio_1hot_encoder #(.N(HPDcacheCfg.u.ways))
        unused_victim_select_i (
            .val_i (unused_ways),
            .val_o (unused_victim_way)
        );

    hpdcache_prio_1hot_encoder #(.N(HPDcacheCfg.u.ways))
        plru_victim_select_i (
            .val_i (plru_ways),
            .val_o (plru_victim_way)
        );

    hpdcache_prio_1hot_encoder #(.N(HPDcacheCfg.u.ways))
        clean_victim_select_i (
            .val_i (clean_ways),
            .val_o (clean_victim_way)
        );

    hpdcache_prio_1hot_encoder #(.N(HPDcacheCfg.u.ways))
        dirty_victim_select_i (
            .val_i (dirty_ways),
            .val_o (dirty_victim_way)
        );

    assign unused_available = |unused_ways;
    assign plru_available   = |plru_ways;
    assign clean_available  = |clean_ways;
    assign dirty_available  = |dirty_ways;

    always_comb begin : victim_way_selection_comb
        priority case (1'b1)
            unused_available: sel_victim_way_o = unused_victim_way;
            plru_available:   sel_victim_way_o = plru_victim_way;
            clean_available:  sel_victim_way_o = clean_victim_way;
            dirty_available:  sel_victim_way_o = dirty_victim_way;
            default:          sel_victim_way_o = '0;
        endcase
    end

    //  -----------------------------------------------------------------------
    //  2. Set Dueling Classifier & Policy Selection
    //  -----------------------------------------------------------------------
    logic is_lru_leader;
    logic is_bip_leader;
    logic use_bip;
    logic insert_at_mru;

    //  Every 32nd set: ...00000 = LRU leader (8 sets), ...00001 = BIP leader (8 sets)
    assign is_lru_leader = (updt_set_i[4:0] == 5'b00000);
    assign is_bip_leader = (updt_set_i[4:0] == 5'b00001);

    logic [3:0] st_stride_hit, st_step_dir; logic st_match, stream_low_prio, is_last_stream_hit;
    always_comb begin : stream_refill_lookup_comb
        st_stride_hit = '0; st_step_dir = '0; st_match = 1'b0;
        for (int i = 0; i < 4; i++) begin
            if (st_valid_q[i]) begin
                if (updt_set_i == st_last_set_q[i] + set_t'(1)) begin
                    if (st_conf_q[i] == 2'd0 || st_dir_q[i] == 1'b0) begin
                        st_stride_hit[i] = 1'b1; st_step_dir[i] = 1'b0;
                        if (st_conf_q[i] >= 2'd2) st_match = 1'b1;
                    end
                end else if (updt_set_i == st_last_set_q[i] - set_t'(1)) begin
                    if (st_conf_q[i] == 2'd0 || st_dir_q[i] == 1'b1) begin
                        st_stride_hit[i] = 1'b1; st_step_dir[i] = 1'b1;
                        if (st_conf_q[i] >= 2'd2) st_match = 1'b1;
                    end
                end
            end
        end
    end
`ifdef DISABLE_STREAM
    assign stream_low_prio = 1'b0;
`else
    assign stream_low_prio = (~csr_override_i) & st_match;
`endif
    assign is_last_stream_hit = (~updt_is_refill_i) & (~csr_override_i) & last_st_valid_q &
                                (updt_set_i == last_st_set_q) & (updt_way_i == last_st_way_q);

    always_comb begin : policy_select_comb
`ifdef DISABLE_BIP
        use_bip = 1'b0;
`else
        if (csr_override_i) begin
            use_bip = 1'b0; // CSR override forces static PLRU baseline
        end else if (is_lru_leader) begin
            use_bip = 1'b0;
        end else if (is_bip_leader) begin
            use_bip = 1'b1;
        end else begin
            use_bip = active_policy_q; // Follower sets obey current winning policy
        end
`endif
    end

    //  Hit -> always promote to MRU
    //  Refill -> MRU if PLRU or 1-in-32 counter hits 0; otherwise LRU (bit = 0)
    assign insert_at_mru = (~updt_is_refill_i) ? (~is_last_stream_hit) : ((~stream_low_prio) && ((~use_bip) || (bip_cnt_q == '0)));

    //  -----------------------------------------------------------------------
    //  3. Bit-PLRU / BIP Update Logic
    //  -----------------------------------------------------------------------
    way_vector_t updt_plru_mru;
    assign updt_plru_mru = plru_q[updt_set_i] | updt_way_i;

    always_comb begin : plru_bip_update_comb
        plru_d = plru_q;
        if (updt_i) begin
            if (insert_at_mru) begin
                plru_d[updt_set_i] = &updt_plru_mru ? updt_way_i : updt_plru_mru;
            end else begin
                //  BIP LRU insertion: leave newly refilled way's PLRU bit at 0
                plru_d[updt_set_i] = plru_q[updt_set_i] & ~updt_way_i;
            end
        end
    end

    //  -----------------------------------------------------------------------
    //  4. Sequential State: PLRU Array, BIP Counter, PSEL, Epoch & Hysteresis
    //  -----------------------------------------------------------------------
    logic [31:0] epoch_cnt_next;
    logic        epoch_done;
    logic        epoch_winner;

    assign epoch_cnt_next = epoch_cnt_q + {28'd0, inst_ret_cnt_i};
    assign epoch_done     = (epoch_cnt_next >= EPOCH_LEN);
    logic psel_tie; assign psel_tie = (psel_q == PSEL_INIT); assign epoch_winner = (psel_q > PSEL_INIT);

    always_ff @(posedge clk_i or negedge rst_ni) begin : adaptive_state_ff
        if (!rst_ni) begin
            plru_q          <= '0;
            psel_q          <= PSEL_INIT;
            bip_cnt_q       <= '0;
            epoch_cnt_q     <= 32'd0;
            active_policy_q <= 1'b0; // Start in static PLRU
            streak_q        <= 1'b0;
            st_valid_q <= '0; st_last_set_q <= '0; st_conf_q <= '0; st_dir_q <= '0; st_rr_q <= '0; last_st_valid_q <= 1'b0; last_st_set_q <= '0; last_st_way_q <= '0;
        end else begin
            //  Update Bit-PLRU array
            if (updt_i) begin
                plru_q <= plru_d;
            end

            //  Simple 1-in-32 counter for BIP MRU promotion (no RNG)
            if (updt_i && updt_is_refill_i && use_bip) begin
                bip_cnt_q <= bip_cnt_q + 1'b1;
            end
            //  Refill-side stream table update (not gated by epoch)
            if (!csr_override_i && updt_i && updt_is_refill_i) begin
                if (stream_low_prio) begin
                    last_st_valid_q <= 1'b1; last_st_set_q <= updt_set_i; last_st_way_q <= updt_way_i;
                end else if (last_st_valid_q && (updt_set_i == last_st_set_q) && (updt_way_i == last_st_way_q)) begin
                    last_st_valid_q <= 1'b0;
                end
                if (|st_stride_hit) begin
                    for (int i = 0; i < 4; i++) if (st_stride_hit[i]) begin
                        st_last_set_q[i] <= updt_set_i; st_dir_q[i] <= st_step_dir[i];
                        if (st_conf_q[i] != 2'd3) st_conf_q[i] <= st_conf_q[i] + 2'd1;
                    end
                end else begin
                    st_valid_q[st_rr_q] <= 1'b1; st_last_set_q[st_rr_q] <= updt_set_i;
                    st_conf_q[st_rr_q]  <= 2'd0; st_rr_q <= st_rr_q + 2'd1;
                end
            end

            //  CSR Override resets adaptive controller back to baseline PLRU
            if (csr_override_i) begin
                active_policy_q <= 1'b0;
                streak_q        <= 1'b0;
                epoch_cnt_q     <= 32'd0;
                psel_q          <= PSEL_INIT;
                st_valid_q <= '0; st_conf_q <= '0; st_dir_q <= '0; st_rr_q <= '0; last_st_valid_q <= 1'b0;
            end else if (epoch_done) begin
                //  2-Epoch Hysteresis decision at Epoch boundary
                if (psel_tie) begin
                    streak_q <= 1'b0;
                end else if (epoch_winner != active_policy_q) begin
                    if (streak_q) begin
                        active_policy_q <= epoch_winner;
                        streak_q        <= 1'b0;
                    end else begin
                        streak_q        <= 1'b1;
                    end
                end else begin
                    streak_q <= 1'b0;
                end

                //  Reset Epoch & PSEL for fresh evaluation in the next Epoch
                epoch_cnt_q <= 32'd0;
                psel_q      <= PSEL_INIT;
            end else begin
                epoch_cnt_q <= epoch_cnt_next;

                //  Saturating PSEL update on Leader Set misses (refills)
                if (updt_i && updt_is_refill_i) begin
                    if (is_lru_leader && (psel_q != PSEL_MAX)) begin
                        psel_q <= psel_q + 1'b1;
                    end else if (is_bip_leader && (psel_q != PSEL_MIN)) begin
                        psel_q <= psel_q - 1'b1;
                    end
                end
            end
        end
    end

endmodule