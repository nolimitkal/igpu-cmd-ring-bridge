// cmd_processor.v : minimal GPU command processor (CP)
//
// Packet header dword: [31:24] opcode | [23:16] payload dwords | [15:0] zero
//   NOP        0x00  (no payload)
//   DRAW_PIXEL 0x01  {y,x}, color
//   FILL_RECT  0x02  {y,x}, {h,w}, color
//
// Pointers count DWORDS, not bytes. head == tail means the ring is empty.
`timescale 1ns/1ps
module cmd_processor #(
    parameter RING_AW = 4                     // ring holds 2^RING_AW dwords
)(
    input  wire               clk,
    input  wire               rst_n,

    // MMIO slave (CPU -> GPU)
    input  wire               mmio_we,
    input  wire [3:0]         mmio_addr,      // 0x0 HEAD, 0x4 TAIL, 0x8 STATUS
    input  wire [31:0]        mmio_wdata,
    output reg  [31:0]        mmio_rdata,

    // Memory read master (GPU -> system RAM)
    output wire               mem_req,
    output wire [RING_AW-1:0] mem_addr,       // dword offset from ring base
    input  wire               mem_rvalid,
    input  wire [31:0]        mem_rdata,

    // Pixel write port (stands in for the render backend)
    output wire               px_valid,
    input  wire               px_ready,
    output wire [15:0]        px_x,
    output wire [15:0]        px_y,
    output wire [31:0]        px_color,

    output reg  [RING_AW-1:0] head_ptr,       // last fully EXECUTED position
    output wire               busy,
    output wire               error
);
    localparam OP_NOP = 8'h00, OP_PIXEL = 8'h01, OP_RECT = 8'h02;
    localparam S_IDLE = 3'd0, S_HEADER = 3'd1, S_PAYLOAD = 3'd2,
               S_EXEC = 3'd3, S_RETIRE = 3'd4, S_ERROR = 3'd5;

    reg [2:0]         state;
    reg [RING_AW-1:0] tail_ptr;               // written by the driver
    reg [RING_AW-1:0] rd_ptr;                 // internal fetch position
    reg [7:0]         opcode;
    reg [1:0]         count, idx;             // payload length / progress
    reg [31:0]        payload [0:2];
    reg [15:0]        dx, dy;                 // offset inside the rectangle

    // ---- MMIO registers ----
    always @(posedge clk) begin
        if (!rst_n)
            tail_ptr <= 0;
        else if (mmio_we && mmio_addr == 4'h4)
            tail_ptr <= mmio_wdata[RING_AW-1:0];      // the "doorbell"
    end

    always @(*) begin
        case (mmio_addr)
            4'h0:    mmio_rdata = head_ptr;
            4'h4:    mmio_rdata = tail_ptr;
            4'h8:    mmio_rdata = {30'd0, error, busy};
            default: mmio_rdata = 32'd0;
        endcase
    end

    // ---- Fetch: only request dwords the driver has published ----
    assign mem_req  = (state == S_HEADER || state == S_PAYLOAD) &&
                      (rd_ptr != tail_ptr);
    assign mem_addr = rd_ptr;

    // ---- Execute ----
    wire        is_rect = (opcode == OP_RECT);
    wire [15:0] width   = is_rect ? payload[1][15:0]  : 16'd1;
    wire [15:0] height  = is_rect ? payload[1][31:16] : 16'd1;
    wire        draws   = (opcode != OP_NOP) && width != 0 && height != 0;

    assign px_valid = (state == S_EXEC) && draws;
    assign px_x     = payload[0][15:0]  + dx;
    assign px_y     = payload[0][31:16] + dy;
    assign px_color = is_rect ? payload[2] : payload[1];

    assign error = (state == S_ERROR);
    assign busy  = !error && (state != S_IDLE || head_ptr != tail_ptr);

    // Header is legal only if opcode and length agree
    wire [7:0] h_op  = mem_rdata[31:24];
    wire [7:0] h_len = mem_rdata[23:16];
    wire       h_ok  = (h_op == OP_NOP   && h_len == 8'd0) ||
                       (h_op == OP_PIXEL && h_len == 8'd2) ||
                       (h_op == OP_RECT  && h_len == 8'd3);

    // ---- Main FSM ----
    always @(posedge clk) begin
        if (!rst_n) begin
            state <= S_IDLE;
            head_ptr <= 0; rd_ptr <= 0;
            opcode <= OP_NOP; count <= 0; idx <= 0;
            dx <= 0; dy <= 0;
        end else begin
            case (state)
                S_IDLE:
                    if (head_ptr != tail_ptr) state <= S_HEADER;

                S_HEADER:
                    if (mem_req && mem_rvalid) begin
                        rd_ptr <= rd_ptr + 1'b1;      // wraps naturally
                        opcode <= h_op;
                        count  <= h_len[1:0];
                        idx    <= 0;
                        dx <= 0; dy <= 0;
                        if (!h_ok)            state <= S_ERROR;
                        else if (h_len == 0)  state <= S_EXEC;
                        else                  state <= S_PAYLOAD;
                    end

                S_PAYLOAD:
                    if (mem_req && mem_rvalid) begin
                        rd_ptr       <= rd_ptr + 1'b1;
                        payload[idx] <= mem_rdata;
                        idx          <= idx + 1'b1;
                        if (idx + 1'b1 == count) state <= S_EXEC;
                    end

                S_EXEC:
                    if (!draws)
                        state <= S_RETIRE;
                    else if (px_ready) begin          // one pixel accepted
                        if (dx != width - 1'b1)
                            dx <= dx + 1'b1;
                        else begin
                            dx <= 0;
                            if (dy != height - 1'b1) dy <= dy + 1'b1;
                            else                     state <= S_RETIRE;
                        end
                    end

                S_RETIRE: begin
                    head_ptr <= rd_ptr;               // packet is complete
                    state    <= S_IDLE;
                end

                default: state <= S_ERROR;            // hung until reset
            endcase
        end
    end
endmodule