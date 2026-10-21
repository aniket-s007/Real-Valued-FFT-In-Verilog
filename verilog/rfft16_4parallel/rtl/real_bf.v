`timescale 1ns/1ps

// real_bf -- halving radix-2 real butterfly (BF box)

module real_bf #(
    parameter WIDTH = 16
) (
    input  wire                    pass_thru,   // 0 = add/sub, 1 = pass through
    input  wire signed [WIDTH-1:0] in1,
    input  wire signed [WIDTH-1:0] in2,
    output wire signed [WIDTH-1:0] out_sum,
    output wire signed [WIDTH-1:0] out_diff
);

    wire signed [WIDTH:0] sum  = pass_thru ? in1 : (in1 + in2);
    wire signed [WIDTH:0] diff = pass_thru ? in2 : (in1 - in2);


    function signed [WIDTH-1:0] halve_clamp;
        input signed [WIDTH:0] raw;
        reg signed [WIDTH-1:0] temp;
        begin
            temp = raw[WIDTH:1];
            if (temp[WIDTH-1] & ~(|temp[WIDTH-2:0]))    //-32768 detected
                halve_clamp = {1'b1, {(WIDTH-2){1'b0}}, 1'b1};  //changed to -32767
            else
                halve_clamp = temp;
        end
    endfunction

    assign out_sum  = halve_clamp(sum);
    assign out_diff = halve_clamp(diff);

endmodule
