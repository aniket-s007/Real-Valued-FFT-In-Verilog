`timescale 1ns/1ps

// rfft16_axil -- AXI4-Lite register wrapper around the 4-parallel RFFT core
//
// This is the same file as pynq/rtl/rfft16_axil.v, copied here next to
// axi_lite_integration_guide.md purely so it's easy to read alongside the
// guide while you're learning it. If you ever change the real one, this
// copy will go stale -- pynq/rtl/rfft16_axil.v is always the source of
// truth (it's the one Vivado actually builds).
//
// 0x00 CTRL    (W)  bit0 = start
// 0x04 STATUS  (R)  bit0 = done, bit1 = busy, bit2 = timeout
// 0x08 CYCLES  (R)  clocks from first input cycle to last output captured
// 0x0C ID      (R)  "RF16"
// 0x40..0x7C  IN[0..15]   x[n], Q1.15, low 16 bits
// 0x80..0xBC  OUT[0..15]  s4[n], sign-extended

module rfft16_axil #(
    parameter WIDTH         = 16,
    parameter TWIDDLE_WIDTH = 14
) (
    input  wire         s_axi_aclk,
    input  wire         s_axi_aresetn,

    input  wire [7:0]   s_axi_awaddr,
    input  wire [2:0]   s_axi_awprot,
    input  wire         s_axi_awvalid,
    output reg          s_axi_awready,
    input  wire [31:0]  s_axi_wdata,
    input  wire [3:0]   s_axi_wstrb,
    input  wire         s_axi_wvalid,
    output reg          s_axi_wready,
    output wire [1:0]   s_axi_bresp,
    output reg          s_axi_bvalid,
    input  wire         s_axi_bready,

    input  wire [7:0]   s_axi_araddr,
    input  wire [2:0]   s_axi_arprot,
    input  wire         s_axi_arvalid,
    output reg          s_axi_arready,
    output reg  [31:0]  s_axi_rdata,
    output wire [1:0]   s_axi_rresp,
    output reg          s_axi_rvalid,
    input  wire         s_axi_rready
);

    localparam [31:0] ID_VALUE = 32'h52463136;

    localparam [1:0] S_IDLE  = 2'd0;
    localparam [1:0] S_RESET = 2'd1;
    localparam [1:0] S_FEED  = 2'd2;
    localparam [1:0] S_WAIT  = 2'd3;

    assign s_axi_bresp = 2'b00;
    assign s_axi_rresp = 2'b00;

    // write channel
    wire        wr_fire = s_axi_awready & s_axi_awvalid & s_axi_wready & s_axi_wvalid;
    wire [5:0]  wr_word = s_axi_awaddr[7:2];

    always @(posedge s_axi_aclk) begin
        if (!s_axi_aresetn) begin
            s_axi_awready <= 1'b0;
            s_axi_wready  <= 1'b0;
            s_axi_bvalid  <= 1'b0;
        end else begin
            if (!s_axi_awready && s_axi_awvalid && s_axi_wvalid && !s_axi_bvalid) begin
                s_axi_awready <= 1'b1;
                s_axi_wready  <= 1'b1;
            end else begin
                s_axi_awready <= 1'b0;
                s_axi_wready  <= 1'b0;
            end

            if (wr_fire && !s_axi_bvalid)
                s_axi_bvalid <= 1'b1;
            else if (s_axi_bvalid && s_axi_bready)
                s_axi_bvalid <= 1'b0;
        end
    end

    // core control
    reg  [1:0]  state;
    reg  [1:0]  rst_cnt;
    reg  [1:0]  feed_k;
    reg  [2:0]  cap_idx;
    reg  [7:0]  timeout_cnt;
    reg  [31:0] cycles;
    reg         core_rst_n;
    reg         done, err;

    wire busy  = (state != S_IDLE);
    wire start = wr_fire && (wr_word == 6'd0) && s_axi_wdata[0] && !busy;

    // sample registers
    reg signed [WIDTH-1:0] in_reg  [0:15];
    reg signed [WIDTH-1:0] out_reg [0:15];

    always @(posedge s_axi_aclk) begin
        if (wr_fire && !busy && (wr_word[5:4] == 2'b01))
            in_reg[wr_word[3:0]] <= s_axi_wdata[WIDTH-1:0];
    end

    // core inputs
    wire core_in_valid = (state == S_FEED);
    wire signed [WIDTH-1:0] x_k     = in_reg[{2'b00, feed_k}];
    wire signed [WIDTH-1:0] x_k_n4  = in_reg[{2'b01, feed_k}];
    wire signed [WIDTH-1:0] x_k_n2  = in_reg[{2'b10, feed_k}];
    wire signed [WIDTH-1:0] x_k_3n4 = in_reg[{2'b11, feed_k}];

    // core
    wire                    core_out_valid;
    wire signed [WIDTH-1:0] s4_p0, s4_p1, s4_p2, s4_p3;

    top_stage1_stage2_stage3_stage4 #(.WIDTH(WIDTH), .TWIDDLE_WIDTH(TWIDDLE_WIDTH)) u_core (
        .clk(s_axi_aclk), .rst_n(core_rst_n & s_axi_aresetn), .in_valid(core_in_valid),
        .x_k(x_k), .x_k_n4(x_k_n4), .x_k_n2(x_k_n2), .x_k_3n4(x_k_3n4),
        .out_valid(core_out_valid),
        .s4_p0(s4_p0), .s4_p1(s4_p1), .s4_p2(s4_p2), .s4_p3(s4_p3)
    );

    // frame sequencer
    always @(posedge s_axi_aclk) begin
        if (!s_axi_aresetn) begin
            state       <= S_IDLE;
            rst_cnt     <= 2'd0;
            feed_k      <= 2'd0;
            cap_idx     <= 3'd0;
            timeout_cnt <= 8'd0;
            cycles      <= 32'd0;
            core_rst_n  <= 1'b1;
            done        <= 1'b0;
            err         <= 1'b0;
        end else begin
            case (state)
                S_IDLE: begin
                    if (start) begin
                        state      <= S_RESET;
                        rst_cnt    <= 2'd0;
                        core_rst_n <= 1'b0;
                        done       <= 1'b0;
                        err        <= 1'b0;
                        cycles     <= 32'd0;
                    end
                end

                // reset the core before every frame
                S_RESET: begin
                    rst_cnt <= rst_cnt + 2'd1;
                    if (rst_cnt == 2'd1) begin
                        core_rst_n  <= 1'b1;
                        state       <= S_FEED;
                        feed_k      <= 2'd0;
                        cap_idx     <= 3'd0;
                        timeout_cnt <= 8'd0;
                    end
                end

                // 4 input cycles
                S_FEED: begin
                    cycles <= cycles + 32'd1;
                    feed_k <= feed_k + 2'd1;
                    if (feed_k == 2'd3)
                        state <= S_WAIT;
                end

                // wait for the last output pulse
                S_WAIT: begin
                    cycles      <= cycles + 32'd1;
                    timeout_cnt <= timeout_cnt + 8'd1;
                    if (timeout_cnt == 8'd255) begin
                        err   <= 1'b1;
                        done  <= 1'b1;
                        state <= S_IDLE;
                    end
                end
            endcase

            // output capture, same port -> index map as the testbench
            if (core_out_valid && busy && cap_idx != 3'd4) begin
                cap_idx <= cap_idx + 3'd1;
                if (cap_idx == 3'd3) begin
                    done  <= 1'b1;
                    state <= S_IDLE;
                end
            end
        end
    end

    always @(posedge s_axi_aclk) begin
        if (core_out_valid && busy && cap_idx != 3'd4) begin
            case (cap_idx[1:0])
                2'd0: begin out_reg[0]  <= s4_p0; out_reg[1]  <= s4_p1; out_reg[2]  <= s4_p2; out_reg[3]  <= s4_p3; end
                2'd1: begin out_reg[4]  <= s4_p0; out_reg[5]  <= s4_p1; out_reg[6]  <= s4_p2; out_reg[7]  <= s4_p3; end
                2'd2: begin out_reg[8]  <= s4_p0; out_reg[9]  <= s4_p1; out_reg[12] <= s4_p2; out_reg[13] <= s4_p3; end
                2'd3: begin out_reg[10] <= s4_p0; out_reg[11] <= s4_p1; out_reg[14] <= s4_p2; out_reg[15] <= s4_p3; end
            endcase
        end
    end

    // read channel
    wire [5:0] rd_word = s_axi_araddr[7:2];

    reg [31:0] rd_data;
    always @(*) begin
        rd_data = 32'd0;
        case (rd_word[5:4])
            2'b00: begin
                case (rd_word[3:0])
                    4'd1:    rd_data = {29'd0, err, busy, done};
                    4'd2:    rd_data = cycles;
                    4'd3:    rd_data = ID_VALUE;
                    default: rd_data = 32'd0;
                endcase
            end
            2'b01:   rd_data = {{(32-WIDTH){in_reg[rd_word[3:0]][WIDTH-1]}}, in_reg[rd_word[3:0]]};
            2'b10:   rd_data = {{(32-WIDTH){out_reg[rd_word[3:0]][WIDTH-1]}}, out_reg[rd_word[3:0]]};
            default: rd_data = 32'd0;
        endcase
    end

    always @(posedge s_axi_aclk) begin
        if (!s_axi_aresetn) begin
            s_axi_arready <= 1'b0;
            s_axi_rvalid  <= 1'b0;
            s_axi_rdata   <= 32'd0;
        end else begin
            if (!s_axi_arready && s_axi_arvalid && !s_axi_rvalid)
                s_axi_arready <= 1'b1;
            else
                s_axi_arready <= 1'b0;

            if (s_axi_arready && s_axi_arvalid && !s_axi_rvalid) begin
                s_axi_rvalid <= 1'b1;
                s_axi_rdata  <= rd_data;
            end else if (s_axi_rvalid && s_axi_rready) begin
                s_axi_rvalid <= 1'b0;
            end
        end
    end

endmodule
