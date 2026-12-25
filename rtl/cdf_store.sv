// CDF store: one 246-bit row per adaptive CDF (address map: cdf_map_pkg, generated): the tile's working copy (mem).
// `init` fills it with the frame's defaults from cdf_def (CDF_ROWS cycles, `busy` high).
//
// Read port: rd_en/rd_addr -> rd_data one cycle later. Write-back port for the adapted row. A write-back
// in the same cycle as a read of the same row is forwarded, and so is one announced for the next cycle
// (wb_pre / wb_pre_addr, the sequencer's done cycle: the row arrives with wb_we a cycle later, as the
// read data would), so a requester may read the row that is about to be overwritten without a stall.
//
// TPE = 2 (an engine that takes two tiles, docs/eight-columns.md): two working copies in one memory, the tile's number
// the low bit of the row address, chosen by `tile` for both ports. `init` with `two` fills both (2 x CDF_ROWS
// cycles). `tile` changes only while no symbol, and so no write-back, is under way.
module cdf_store
  import cdf_map_pkg::*;
#(
    parameter int TPE = 1                      // working copies: tiles an engine takes (1 or 2)
) (
    input  logic                clk,
    input  logic                rst,
    // the frame's defaults (cdf_def): asked for, the row read in this clock, and its data in the next
    output logic                def_rq,
    input  logic [CDF_AW-1:0]   def_row,
    input  logic [245:0]        def_q,
    // tile start: copy defaults into the working store
    input  logic                init,
    input  logic                two,           // with init: fill both working copies
    output logic                busy,
    input  logic                tile,          // the working copy read and written (0 when TPE = 1)
    // requester read
    input  logic                rd_en,
    input  logic [CDF_AW-1:0]   rd_addr,
    output logic [245:0]        rd_data,
    output logic [245:0]      rd_raw,        // the parts of rd_data = rd_hit ? rd_alt : rd_raw: the memory's own word,
    output logic [245:0]      rd_alt,        // the forwarded one, and which of the two (from registers): a reader with
    output logic              rd_hit,        // more to choose from puts the memory's late word last (K60-41)
    // requester write-back (adapted row)
    input  logic                wb_we,
    input  logic [CDF_AW-1:0]   wb_addr,
    input  logic [245:0]        wb_data,
    input  logic                wb_pre,
    input  logic [CDF_AW-1:0]   wb_pre_addr
);
    // 1269 x 246 bits a copy. Block RAM (14 BRAM36 apiece on the K26): the working store's read is the start of
    // the symbol loop and a BRAM's clock-to-out is a third of an UltraRAM's with its cascade (the auto choice
    // was LUT RAM, 5.6k LUTs; UltraRAM was used until 2026-10-14).
    localparam int TB = (TPE > 1) ? 1 : 0;     // the tile's bits on the working store's address
    localparam int MAW = CDF_AW + TB;
    (* ram_style = "block" *) logic [245:0] mem     [0:TPE*CDF_ROWS-1];

    // init copy engine: the defaults' row def_row is read this cycle, written next cycle; with two working copies the rows
    // go round twice
    logic [CDF_AW-1:0] cp_i;                   // rows copied so far
    logic              cp_run, cp_wr;
    logic              cp_two, cp_t, cp_wr_t;  // both copies wanted; the copy being filled, and a clock later
    logic [CDF_AW-1:0] cp_wr_addr;
    always_ff @(posedge clk) begin
        if (rst) begin
            cp_run <= 1'b0; cp_wr <= 1'b0; cp_i <= '0; cp_two <= 1'b0; cp_t <= 1'b0;
        end else begin
            cp_wr <= cp_run;
            cp_wr_addr <= def_row; cp_wr_t <= cp_t;
            if (init) begin
                cp_run <= 1'b1; cp_i <= '0; cp_two <= (TPE > 1) && two; cp_t <= 1'b0;
            end else if (cp_run) begin
                cp_i <= cp_i + 1'b1;
                if (cp_i == CDF_AW'(CDF_ROWS - 1)) begin
                    cp_i <= '0;
                    if (cp_two && !cp_t) cp_t <= 1'b1;   // once more, into the second copy
                    else cp_run <= 1'b0;
                end
            end
        end
    end
    assign busy = cp_run | cp_wr | init;
    assign def_rq = cp_run;

    // working store: one write port (copy engine has priority; requesters never write while busy)
    logic              we;
    logic [CDF_AW-1:0] wa;
    logic              wt;
    logic [MAW-1:0]    wa_m, ra_m;             // {row, tile}: the two copies' rows side by side, so no address is unused
    logic [245:0]      wd;
    always_comb begin
        we = cp_wr | wb_we;
        wa = cp_wr ? cp_wr_addr : wb_addr;
        wt = cp_wr ? cp_wr_t : tile;
        wd = cp_wr ? def_q : wb_data;
    end
    assign wa_m = MAW'({wa, wt} >> (1 - TB));
    assign ra_m = MAW'({rd_addr, tile} >> (1 - TB));
    always_ff @(posedge clk)
        if (we) mem[wa_m] <= wd;

    // Read: the memory's own output register (plain synchronous read, so it maps to the RAM's port register),
    // plus a forwarding register for a same-cycle write-back of the row being read. Both hold until the next rd_en.
    logic [245:0] fwd_d;
    logic         fwd_v, fwd_next;
    always_ff @(posedge clk)
        if (rd_en) rd_raw <= mem[ra_m];
    always_ff @(posedge clk) begin
        if (rd_en) begin
            fwd_v <= we && wa == rd_addr;
            fwd_d <= wd;
        end
        fwd_next <= rd_en && wb_pre && wb_pre_addr == rd_addr;   // one cycle: the write-back is on wb_data then
    end
    assign rd_hit  = fwd_next || fwd_v;
    assign rd_alt  = fwd_next ? wb_data : fwd_d;
    assign rd_data = rd_hit ? rd_alt : rd_raw;
endmodule
