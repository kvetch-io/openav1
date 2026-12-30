// Bench top (tb/test_cdf_wires.py; not in the decoder): the way of a CDF row over 64 wires from end to end (K60-264): the frame's
// defaults through cdf_gather into cdf_def, an engine's store, which copies them and takes write-backs, and a save of it
// through cdf_pick and cdf_save.
module cdf_wires_tb_top
  import cdf_map_pkg::*;
(
    input  logic              clk,
    input  logic              rst,
    input  logic              def_we,
    input  logic [CDF_AW-1:0] def_addr,
    input  logic [1:0]        def_grp,
    input  logic [63:0]       def_data,
    input  logic              init, two,
    output logic              busy,
    input  logic              tile,
    input  logic              wb_we,
    input  logic [CDF_AW-1:0] wb_addr,
    input  logic [245:0]      wb_data,
    input  logic              start, stop, take,
    output logic              beat_v,
    output logic [63:0]       beat,
    output logic              rb_en,
    output logic [CDF_AW-1:0] rb_addr,
    output logic [1:0]        rb_grp
);
    logic row_we, rq; logic [245:0] row_d, q, rd_data; logic [CDF_AW-1:0] row; logic [63:0] rb_data; logic rb_v;
    cdf_gather u_gather (.clk, .rst, .we(def_we), .addr(def_addr), .grp(def_grp), .d(def_data), .row_we, .row(row_d));
    cdf_def u_def (.clk, .rst, .def_we(row_we), .def_addr, .def_data(row_d), .rq, .row, .q);
    cdf_store #(.TPE(2)) u_store (.clk, .rst, .def_rq(rq), .def_row(row), .def_q(q), .init, .two, .busy, .tile, .rd_en(rb_en), .rd_addr(rb_addr), .rd_data,
        .rd_raw(), .rd_alt(), .rd_hit(), .wb_we, .wb_addr, .wb_data, .wb_pre(1'b0), .wb_pre_addr('0));
    cdf_pick u_pick (.clk, .en(rb_en), .addr(rb_addr), .grp(rb_grp), .row(rd_data), .q(rb_data), .qv(rb_v));
    cdf_save u_save (.clk, .rst, .start, .stop, .rb_en, .rb_addr, .rb_grp, .rb_data, .beat_v, .beat, .take);
`ifndef SYNTHESIS    // the fault runs read this file with yosys, which has no $fatal in a clocked block
    // the pick says itself when its data is there: tile_syntax puts it on the block record's wires by that (K60-277)
    logic [1:0] asked; initial asked = '0;
    always @(posedge clk) begin
        asked <= {asked[0], rb_en};
        if (!rst && rb_v != asked[1]) $fatal(1, "cdf_wires_tb_top: cdf_pick's qv %0d, a request two clocks ago %0d", rb_v, asked[1]);
    end
`endif
endmodule
