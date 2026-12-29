// Symbol sequencer: one adaptive symbol (or bool) end to end -- CDF row read from cdf_store, msac
// request, response, adapted-row write-back. Every syntax-decoding FSM drives one of these.
//
//   go (with addr/n/kind)  ->  cycle+1: msac request (row read overlaps the go cycle)
//                          ->  cycle+2 (if msac accepted at once): done=1, sym valid
//                          ->  cycle+3: the adapted row (msac's second stage) written back; a re-read of that row
//                              issued at cycle+2 (the next symbol) takes the write-back data (cdf_wb_pre tells
//                              cdf_store about it for any other requester)
// kind: 0 adaptive symbol (row at addr), 1 fixed-probability bool with probability f_in (no CDF access),
//       2 equiprobable bool (no CDF access), 3 peek: return the row at addr on row_out, no msac. n = N-1.
// LIT = 1 (coef_rd's, K60-286): an equiprobable bool goes to msac in the clock of its `go`, and where msac takes it there
// (no second stage running, bits at hand) done and sym come in the next clock: a bit a clock, each asked for in the clock the one
// before it arrives. Then `go` and `kind` are in msac's path; the control side, whose go is late, keeps LIT = 0.
module sym_seq
  import cdf_map_pkg::*;
#(
    parameter bit LIT = 1'b0
) (
    input  logic              clk,
    input  logic              rst,
    input  logic              go,
    input  logic [CDF_AW-1:0] addr,
    input  logic [3:0]        n,
    input  logic [1:0]        kind,
    input  logic [15:0]       f_in,          // kind 1: the bool's inverted probability (icdf[0]); row entries ignored
    output logic              busy,
    output logic              done,
    output logic [3:0]        sym,
    output logic [245:0]      row_out,       // kind 3 (peek): the row at addr, valid with done
    // cdf store
    output logic              cdf_rd_en,
    output logic [CDF_AW-1:0] cdf_rd_addr,
    input  logic [245:0]      cdf_rd_data,
    input  logic [245:0]      cdf_rd_alt,    // cdf_store's rd_alt / rd_hit
    input  logic              cdf_rd_hit,
    output logic              cdf_wb_we,
    output logic [CDF_AW-1:0] cdf_wb_addr,
    output logic [245:0]      cdf_wb_data,
    output logic              cdf_wb_pre,    // the cycle before cdf_wb_we, with cdf_wb_pre_addr
    output logic [CDF_AW-1:0] cdf_wb_pre_addr,
    // msac
    output logic              req_valid,
    output logic              req_lit,       // an equiprobable bool in the clock of its go (LIT = 1), beside req_valid / req_kind, which are registers' alone
    input  logic              req_ready,
    output logic [1:0]        req_kind,
    output logic [3:0]        req_n,
    output logic [239:0]      req_cdf,
    output logic [5:0]        req_cnt,
    output logic              req_raw,       // the row is the memory's word as it comes out (cdf_store rd_raw): the owner of
                                             // msac's port puts it there in place of req_cdf / req_cnt, as its last choice
    input  logic              resp_valid,
    input  logic [3:0]        resp_sym,
    input  logic [239:0]      resp_cdf,      // valid the cycle after resp_valid
    input  logic [5:0]        resp_cnt
);
    typedef enum logic [1:0] {S_IDLE, S_REQ, S_RESP} st_t;
    st_t st;
    logic [CDF_AW-1:0] l_addr;
    logic [3:0]        l_n;
    logic [1:0]        l_kind;
    logic [15:0]       l_f;
    logic [245:0]      row;           // CDF row captured for the request (held while waiting for ready)

    assign cdf_rd_en   = go && (kind == 2'd0 || kind == 2'd3);
    assign cdf_rd_addr = addr;

    // a new `go` is accepted when idle or in the very cycle the previous symbol completes (back-to-back
    // symbols; the previous row's write-back and the new row's read happen together -- cdf_store forwards)
    wire accept_go = go && (st == S_IDLE || (st == S_RESP && resp_valid) || (st == S_REQ && l_kind == 2'd3));

    logic lit_slow;                    // simulation: every bit through S_REQ, two clocks, as before K60-286
`ifndef SYNTHESIS
    initial lit_slow = $test$plusargs("lit_slow") != 0;
`else
    assign lit_slow = 1'b0;
`endif
    wire lit_now = LIT && accept_go && (kind == 2'd2) && !lit_slow;    // a bit asked of msac in this clock

    always_ff @(posedge clk) begin
        if (rst) begin
            st <= S_IDLE;
        end else begin
            if (accept_go) begin
                l_addr <= addr; l_n <= n; l_kind <= kind; l_f <= f_in;
                st <= (lit_now && req_ready) ? S_RESP : S_REQ;
            end else begin
                case (st)
                    S_REQ:  if (l_kind == 2'd3) st <= S_IDLE;
                            else if (req_ready) st <= S_RESP;
                    S_RESP: if (resp_valid) st <= S_IDLE;
                    default: st <= S_IDLE;
                endcase
            end
        end
    end

    // write-back one cycle after done (the adapted row leaves msac's second stage then)
    logic              wb_pend;
    logic [CDF_AW-1:0] wb_addr_r;
    always_ff @(posedge clk) begin
        wb_pend <= !rst && done && (l_kind == 2'd0);
        wb_addr_r <= l_addr;
    end
    // request: in S_REQ the row read issued at `go` is on cdf_rd_data (first S_REQ cycle); hold a copy. A row re-read in
    // the done cycle of the previous symbol gets that symbol's write-back from cdf_store (wb_pre -> fwd_next).
    logic first_req;
    always_ff @(posedge clk) first_req <= accept_go;
    always_ff @(posedge clk) if (first_req) row <= cdf_rd_data;
    wire [245:0] row_now = first_req ? cdf_rd_alt : row;      // where req_raw does not hold
    assign req_raw   = first_req && !cdf_rd_hit && (l_kind != 2'd1);

    assign req_valid = (st == S_REQ) && (l_kind != 2'd3);
    assign req_lit   = lit_now;
    assign req_kind  = l_kind;
    assign req_n     = l_n;
    assign req_cdf   = (l_kind == 2'd1) ? {224'd0, l_f} : row_now[239:0];
    assign req_cnt   = row_now[245:240];
    assign row_out   = first_req ? cdf_rd_data : row;

    assign busy = (st != S_IDLE);
    assign done = ((st == S_RESP) && resp_valid) || ((st == S_REQ) && l_kind == 2'd3);
    assign sym  = resp_sym;

    assign cdf_wb_pre      = done && (l_kind == 2'd0);
    assign cdf_wb_pre_addr = l_addr;
    assign cdf_wb_we   = wb_pend;
    assign cdf_wb_addr = wb_addr_r;
    assign cdf_wb_data = {resp_cnt, resp_cdf};
`ifndef SYNTHESIS
    // the row has room for the symbol: cdf_map_pkg puts tables of up to 4, 2 and 16 symbols at numbers 0.., 10.., 11..
    always_ff @(posedge clk)
        if (!rst && accept_go && kind == 2'd0 && n > (!addr[CDF_AW-1] ? 4'd3 : !addr[CDF_AW-2] ? 4'd1 : 4'd15))
            $fatal(1, "sym_seq %m: row %0d asked for with %0d symbols", addr, n + 1);
    always_ff @(posedge clk)
        if (!rst && first_req && l_kind == 2'd0 && wb_pend && wb_addr_r == l_addr && cdf_rd_data != {resp_cnt, resp_cdf})
            $fatal(1, "sym_seq %m: row %0d read without the write-back of the symbol before", l_addr);
`endif
endmodule
