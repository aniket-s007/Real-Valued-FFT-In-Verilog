`timescale 1ns/1ps

// tb_rfft16_axil.v -- drives rfft16_axil through plain AXI4-Lite reads and
// writes, exactly the way the PYNQ notebook will (write 16 samples, write
// start, poll status, read 16 results).
//
// Checks, per frame:
//   1. the 16 OUT registers equal what a bare top_stage1_stage2_stage3_stage4
//      (reset, then the 4 input cycles, fed straight from this testbench)
//      produces for the same samples;
//   2. frames run back to back with no AXI reset in between, which is what
//      the per-frame core reset in the wrapper exists to allow.
//
// Every frame's inputs / outputs / cycle count are also written to
// sim_frames.txt so scripts/check_sim_frames.py can compare the raw ints
// against the python fixed-point model (rfft16_sw.py) bit for bit.

module tb_rfft16_axil;

    parameter WIDTH = 16;
    parameter TWIDDLE_WIDTH = 14;
    localparam real SCALE = (1 << (WIDTH - 1));
    localparam NFRAMES = 9;

    reg clk, rstn;
    initial clk = 0;
    always #5 clk = ~clk;

    // AXI-Lite master signals
    reg  [7:0]  awaddr, araddr;
    reg         awvalid, wvalid, bready, arvalid, rready;
    reg  [31:0] wdata;
    wire        awready, wready, bvalid, arready, rvalid;
    wire [31:0] rdata;
    wire [1:0]  bresp, rresp;

    rfft16_axil #(.WIDTH(WIDTH), .TWIDDLE_WIDTH(TWIDDLE_WIDTH)) dut (
        .s_axi_aclk(clk), .s_axi_aresetn(rstn),
        .s_axi_awaddr(awaddr), .s_axi_awprot(3'b000), .s_axi_awvalid(awvalid), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wstrb(4'hF), .s_axi_wvalid(wvalid), .s_axi_wready(wready),
        .s_axi_bresp(bresp), .s_axi_bvalid(bvalid), .s_axi_bready(bready),
        .s_axi_araddr(araddr), .s_axi_arprot(3'b000), .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rdata(rdata), .s_axi_rresp(rresp), .s_axi_rvalid(rvalid), .s_axi_rready(rready)
    );

    // AXI-Lite write
    task axi_write;
        input [7:0]  addr;
        input [31:0] data;
        begin
            @(negedge clk);
            awaddr = addr; wdata = data; awvalid = 1; wvalid = 1;
            @(posedge clk);
            while (!(awready && wready)) @(posedge clk);
            @(negedge clk);
            awvalid = 0; wvalid = 0; bready = 1;
            @(posedge clk);
            while (!bvalid) @(posedge clk);
            @(negedge clk);
            bready = 0;
        end
    endtask

    // AXI-Lite read
    task axi_read;
        input  [7:0]  addr;
        output [31:0] data;
        begin
            @(negedge clk);
            araddr = addr; arvalid = 1; rready = 1;
            @(posedge clk);
            while (!arready) @(posedge clk);
            @(negedge clk);
            arvalid = 0;
            @(posedge clk);
            while (!rvalid) @(posedge clk);
            data = rdata;
            @(negedge clk);
            rready = 0;
        end
    endtask

    // test frame
    reg signed [WIDTH-1:0] x_mem [0:15];
    real x_real [0:15];
    integer seed;

    // reference: bare core, fed straight from the testbench
    reg ref_rst_n, ref_in_valid;
    reg signed [WIDTH-1:0] ref_x_k, ref_x_k_n4, ref_x_k_n2, ref_x_k_3n4;
    wire ref_valid;
    wire signed [WIDTH-1:0] ref_p0, ref_p1, ref_p2, ref_p3;

    top_stage1_stage2_stage3_stage4 #(.WIDTH(WIDTH), .TWIDDLE_WIDTH(TWIDDLE_WIDTH)) ref_core (
        .clk(clk), .rst_n(ref_rst_n), .in_valid(ref_in_valid),
        .x_k(ref_x_k), .x_k_n4(ref_x_k_n4), .x_k_n2(ref_x_k_n2), .x_k_3n4(ref_x_k_3n4),
        .out_valid(ref_valid),
        .s4_p0(ref_p0), .s4_p1(ref_p1), .s4_p2(ref_p2), .s4_p3(ref_p3)
    );

    reg signed [WIDTH-1:0] ref_mem [0:15];
    integer ref_cap;
    initial ref_cap = 0;
    always @(posedge clk) begin
        if (!ref_rst_n)
            ref_cap <= 0;
        else if (ref_valid) begin
            case (ref_cap)
                0: begin ref_mem[0]  <= ref_p0; ref_mem[1]  <= ref_p1; ref_mem[2]  <= ref_p2; ref_mem[3]  <= ref_p3; end
                1: begin ref_mem[4]  <= ref_p0; ref_mem[5]  <= ref_p1; ref_mem[6]  <= ref_p2; ref_mem[7]  <= ref_p3; end
                2: begin ref_mem[8]  <= ref_p0; ref_mem[9]  <= ref_p1; ref_mem[12] <= ref_p2; ref_mem[13] <= ref_p3; end
                default: begin ref_mem[10] <= ref_p0; ref_mem[11] <= ref_p1; ref_mem[14] <= ref_p2; ref_mem[15] <= ref_p3; end
            endcase
            ref_cap <= ref_cap + 1;
        end
    end

    task run_reference;
        integer k;
        begin
            @(negedge clk);
            ref_rst_n = 0; ref_in_valid = 0;
            @(negedge clk);
            @(negedge clk);
            ref_rst_n = 1;
            for (k = 0; k < 4; k = k + 1) begin
                @(negedge clk);
                ref_in_valid = 1;
                ref_x_k     = x_mem[k];
                ref_x_k_n4  = x_mem[k+4];
                ref_x_k_n2  = x_mem[k+8];
                ref_x_k_3n4 = x_mem[k+12];
            end
            @(negedge clk);
            ref_in_valid = 0;
            repeat (14) @(negedge clk);
        end
    endtask


    function signed [WIDTH-1:0] to_fixed;
        input real val;
        real scaled;
        begin
            scaled = val * SCALE;
            if (val >= 0.0)
                to_fixed = $rtoi(scaled + 0.5);
            else
                to_fixed = $rtoi(scaled - 0.5);
        end
    endfunction

    task load_frame;
        input integer f;
        integer i;
        begin
            case (f)
                0, 5: begin
                    x_real[0]  =  0.10; x_real[1]  = -0.25; x_real[2]  =  0.40; x_real[3]  = -0.55;
                    x_real[4]  =  0.65; x_real[5]  = -0.05; x_real[6]  =  0.30; x_real[7]  = -0.80;
                    x_real[8]  =  0.15; x_real[9]  =  0.45; x_real[10] = -0.35; x_real[11] =  0.60;
                    x_real[12] = -0.70; x_real[13] =  0.20; x_real[14] = -0.10; x_real[15] =  0.50;
                    for (i = 0; i < 16; i = i + 1) x_mem[i] = to_fixed(x_real[i]);
                end
                1: for (i = 0; i < 16; i = i + 1) x_mem[i] = ($random(seed) % 16384);
                2: for (i = 0; i < 16; i = i + 1) x_mem[i] = $random(seed);
                3: for (i = 0; i < 16; i = i + 1) x_mem[i] = -(1 << (WIDTH - 1));
                6: begin
                    for (i = 0; i < 16; i = i + 1) x_mem[i] = 0;
                    x_mem[0] = (1 << (WIDTH - 1)) - 1;
                    x_mem[8] = -(1 << (WIDTH - 1));
                end
                7: for (i = 0; i < 16; i = i + 1)
                       x_mem[i] = (i % 2 == 0) ? (((i / 2) % 2 == 0) ? ((1 << (WIDTH - 1)) - 1) : -(1 << (WIDTH - 1))) : 0;
                8: for (i = 0; i < 16; i = i + 1)
                       x_mem[i] = ($random(seed) & 1) ? ((1 << (WIDTH - 1)) - 1) : -(1 << (WIDTH - 1));
                default: for (i = 0; i < 16; i = i + 1) x_mem[i] = (1 << (WIDTH - 1)) - 1;
            endcase
        end
    endtask

    integer fh, f, i, mism, total_mism, cycles_seen;
    reg [31:0] rd, status;
    reg signed [WIDTH-1:0] got [0:15];
    integer poll;

    initial begin
        seed = 32'h1234abcd;
        rstn = 0;
        awvalid = 0; wvalid = 0; bready = 0; arvalid = 0; rready = 0;
        awaddr = 0; araddr = 0; wdata = 0;
        ref_rst_n = 0; ref_in_valid = 0;
        ref_x_k = 0; ref_x_k_n4 = 0; ref_x_k_n2 = 0; ref_x_k_3n4 = 0;
        repeat (5) @(negedge clk);
        rstn = 1;
        repeat (2) @(negedge clk);

        fh = $fopen("sim_frames.txt", "w");
        total_mism = 0;

        axi_read(8'h0C, rd);
        $display("ID register: 0x%08h (%s)", rd, (rd == 32'h52463136) ? "ok" : "WRONG");
        if (rd != 32'h52463136) total_mism = total_mism + 1;

        for (f = 0; f < NFRAMES; f = f + 1) begin
            load_frame(f);
            run_reference;

            // samples -> IN registers
            for (i = 0; i < 16; i = i + 1)
                axi_write(8'h40 + 4*i, {16'd0, x_mem[i]});
            axi_read(8'h40 + 4*5, rd);
            if ($signed(rd) != x_mem[5]) begin
                $display("frame %0d: IN[5] readback %0d, expected %0d", f, $signed(rd), x_mem[5]);
                total_mism = total_mism + 1;
            end

            // start, poll status
            axi_write(8'h00, 32'd1);
            poll = 0;
            status = 0;
            while (!status[0] && poll < 400) begin
                axi_read(8'h04, status);
                poll = poll + 1;
            end
            axi_read(8'h08, rd);
            cycles_seen = rd;

            // OUT registers -> compare
            mism = 0;
            for (i = 0; i < 16; i = i + 1) begin
                axi_read(8'h80 + 4*i, rd);
                got[i] = rd[WIDTH-1:0];
                if (rd !== {{(32-WIDTH){ref_mem[i][WIDTH-1]}}, ref_mem[i]}) mism = mism + 1;
            end

            $display("frame %0d: status=0x%0h cycles=%0d mismatches vs bare core=%0d  %s",
                     f, status, cycles_seen, mism, (mism == 0 && status[2] == 0 && status[0] == 1) ? "PASS" : "FAIL");
            if (mism != 0 || status[2] || !status[0]) total_mism = total_mism + 1;

            $fwrite(fh, "frame %0d\n", f);
            $fwrite(fh, "IN");
            for (i = 0; i < 16; i = i + 1) $fwrite(fh, " %0d", x_mem[i]);
            $fwrite(fh, "\nOUT");
            for (i = 0; i < 16; i = i + 1) $fwrite(fh, " %0d", got[i]);
            $fwrite(fh, "\nCYCLES %0d\n", cycles_seen);
        end

        $fclose(fh);
        if (total_mism == 0)
            $display("RFFT16_AXIL: ALL %0d FRAMES MATCH THE BARE CORE", NFRAMES);
        else
            $display("RFFT16_AXIL: %0d PROBLEMS -- CHECK ABOVE", total_mism);
        $finish;
    end

endmodule
