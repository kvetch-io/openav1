// What an integrator needs of the decoder beside its register file and its buses (docs/datasheet.md "Interrupt, idle, lock"): the interrupt with its
// mask, a watchdog that is one of its causes, and the lock on the registers through which data of the stream can be read. All of it is on the clock
// that never stops, and a soft reset (CTRL bit 0) leaves it alone: only aresetn clears it.
//   word 0 IRQ_STATUS  R/W1C [7:0]  a cause that has come since it was last cleared. One that comes in the clock of the clear stays
//   word 1 IRQ_MASK    RW    [7:0]  1: the cause raises irq. 0 after aresetn
//   word 2 WATCHDOG    RW    [15:0] the limit in units of 65,536 clocks, 0 (after aresetn): off. A write starts the count again
//   word 3 READ_LOCK   RW    [0] 1: locked, until aresetn. [1] R: the reads are open now (the pin is up and the lock is not set)
// irq is a level from a register: up as long as a cause stands that the mask lets through.
module host_ctl #(
    parameter int UNIT = 16                    // bits of the watchdog's unit
) (
    input  logic        clk,
    input  logic        aresetn,
    input  logic        we,                    // a write to one of the four words
    input  logic [1:0]  wa,
    input  logic [31:0] wd,
    input  logic [3:0]  ws,
    input  logic [1:0]  ra,
    output logic [31:0] rd,
    input  logic [7:0]  ev,                    // the causes, each up for the clock in which it comes ([6] is the watchdog's own and not looked at)
    input  logic        busy,                  // there is work that must end
    input  logic        step,                  // a part of it has ended
    input  logic        read_en,               // the pin
    output logic        read_ok,
    output logic        irq
);
    logic [7:0]  st, mask, set;
    logic [15:0] lim;
    logic [UNIT+15:0] n;
    logic        lock, hit;
    assign set = {ev[7], hit, ev[5:0]};
    assign hit = busy && lim != '0 && n == {lim - 16'd1, {UNIT{1'b1}}};
    always_ff @(posedge clk) begin
        if (!aresetn) begin
            st <= '0; mask <= '0; lim <= '0; lock <= 1'b0; irq <= 1'b0; read_ok <= 1'b0; n <= '0;
        end else begin
            st <= (st & ~((we && wa == 2'd0 && ws[0]) ? wd[7:0] : 8'd0)) | set;
            if (we && wa == 2'd1 && ws[0]) mask <= wd[7:0];
            if (we && wa == 2'd2) begin if (ws[0]) lim[7:0] <= wd[7:0]; if (ws[1]) lim[15:8] <= wd[15:8]; end
            if (we && wa == 2'd3 && ws[0] && wd[0]) lock <= 1'b1;
            irq <= |(st & mask);
            read_ok <= read_en && !lock && !(we && wa == 2'd3 && ws[0] && wd[0]);
            n <= (!busy || step || hit || lim == '0 || (we && wa == 2'd2)) ? '0 : n + 1'b1;
        end
    end
    always_comb case (ra)
        2'd0:    rd = 32'(st);
        2'd1:    rd = 32'(mask);
        2'd2:    rd = 32'(lim);
        default: rd = {30'd0, read_ok, lock};
    endcase
endmodule
