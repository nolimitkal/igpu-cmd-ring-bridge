// tb_cmd_processor.v : self-checking testbench. The TB plays the CPU driver,
// the system RAM, and the framebuffer.
`timescale 1ns/1ps
module tb_cmd_processor;
    localparam RING_AW = 4, DEPTH = 1 << RING_AW;

    reg         clk = 0, rst_n = 0;
    reg         mmio_we = 0;
    reg  [3:0]  mmio_addr = 0;
    reg  [31:0] mmio_wdata = 0;
    wire [31:0] mmio_rdata;
    wire        mem_req;
    wire [RING_AW-1:0] mem_addr, head_ptr;
    reg         mem_rvalid = 0;
    reg  [31:0] mem_rdata = 0;
    wire        px_valid, busy, error;
    reg         px_ready = 0;
    wire [15:0] px_x, px_y;
    wire [31:0] px_color;

    reg [31:0] ring [0:DEPTH-1];          // "unified memory"
    reg [31:0] fb   [0:63];               // 8x8 framebuffer
    integer    tail = 0, errors = 0, pixels = 0;

    cmd_processor #(.RING_AW(RING_AW)) dut (
        .clk(clk), .rst_n(rst_n),
        .mmio_we(mmio_we), .mmio_addr(mmio_addr),
        .mmio_wdata(mmio_wdata), .mmio_rdata(mmio_rdata),
        .mem_req(mem_req), .mem_addr(mem_addr),
        .mem_rvalid(mem_rvalid), .mem_rdata(mem_rdata),
        .px_valid(px_valid), .px_ready(px_ready),
        .px_x(px_x), .px_y(px_y), .px_color(px_color),
        .head_ptr(head_ptr), .busy(busy), .error(error));

    always #5 clk = ~clk;

    // RAM model: answers a request one cycle later
    always @(posedge clk) begin
        mem_rvalid <= mem_req && !mem_rvalid;
        mem_rdata  <= ring[mem_addr];
    end

    // Framebuffer model with backpressure (ready every other cycle)
    always @(posedge clk) begin
        px_ready <= ~px_ready;
        if (px_valid && px_ready) begin
            pixels = pixels + 1;
            if (px_x < 8 && px_y < 8) fb[px_y*8 + px_x] <= px_color;
            else begin errors = errors + 1; $display("FAIL: pixel out of bounds"); end
        end
    end

    // Report each retired packet
    always @(posedge clk)
        if (rst_n && dut.state == dut.S_RETIRE)
            $display("  executed opcode 0x%02h, head -> %0d", dut.opcode, dut.rd_ptr);

    task check(input cond, input [255:0] msg);
        if (cond !== 1'b1) begin errors = errors + 1; $display("FAIL: %0s", msg); end
    endtask

    task push(input [31:0] dword);        // driver writes RAM only
        begin ring[tail] = dword; tail = (tail + 1) % DEPTH; end
    endtask

    task ring_doorbell;                   // driver writes TAIL over MMIO
        begin
            @(negedge clk); mmio_we = 1; mmio_addr = 4'h4; mmio_wdata = tail;
            @(negedge clk); mmio_we = 0;
        end
    endtask

    task wait_idle;
        integer n;
        begin
            n = 0;
            @(negedge clk);
            while (busy && n < 1000) begin @(negedge clk); n = n + 1; end
            check(n < 1000, "timeout waiting for idle");
        end
    endtask

    integer i;
    initial begin
        for (i = 0; i < 64; i = i + 1) fb[i] = 0;
        repeat (3) @(negedge clk);
        rst_n = 1;

        $display("Batch 1: NOP, DRAW_PIXEL, FILL_RECT");
        push(32'h0000_0000);                                   // NOP
        push(32'h0102_0000); push(32'h0001_0002);              // pixel (2,1)
        push(32'hFFFF_0000);
        push(32'h0203_0000); push(32'h0004_0003);              // rect at (3,4)
        push(32'h0002_0003); push(32'hFF00_FF00);              // 3 wide, 2 tall
        check(head_ptr == 0 && !busy, "GPU moved before doorbell");
        ring_doorbell;
        check(busy, "busy not set after doorbell");
        wait_idle;
        check(head_ptr == 8, "head did not reach 8");
        check(fb[1*8+2] == 32'hFFFF_0000, "single pixel wrong");
        check(fb[4*8+3] == 32'hFF00_FF00, "rect first pixel wrong");
        check(fb[5*8+5] == 32'hFF00_FF00, "rect last pixel wrong");
        check(fb[5*8+6] == 0, "rect overshot");
        check(pixels == 7, "expected 7 pixels");

        $display("Batch 2: two rects, second one wraps the ring");
        push(32'h0203_0000); push(32'h0000_0000);
        push(32'h0001_0001); push(32'h0000_00AA);
        push(32'h0203_0000); push(32'h0007_0007);
        push(32'h0001_0001); push(32'h0000_00BB);
        ring_doorbell;
        wait_idle;
        check(head_ptr == 0, "head did not wrap to 0");
        check(fb[0] == 32'hAA && fb[63] == 32'hBB, "wrap batch pixels wrong");
        check(pixels == 9, "expected 9 pixels");

        $display("Batch 3: illegal opcode");
        push(32'h7F00_0000);
        ring_doorbell;
        repeat (20) @(negedge clk);
        mmio_addr = 4'h8; #1;
        check(error && !busy && mmio_rdata == 32'h2, "error status wrong");
        check(head_ptr == 0, "head advanced past bad packet");

        if (errors == 0) $display("PASS: all checks");
        else             $display("FAILED: %0d errors", errors);
        $finish;
    end
endmodule