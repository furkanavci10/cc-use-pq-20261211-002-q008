module charge_book (
    input wire clk,
    input wire rst,
    input wire [1:0] bay,
    input wire opened,
    input wire bill_sample,
    input wire [23:0] delta,
    input wire [23:0] cap,
    input wire [15:0] price,
    output reg [31:0] units,
    output reg [47:0] amount,
    output reg [31:0] cap_excess,
    output reg cap_reached,
    output reg cap_report,
    output reg arithmetic_limited,
    output reg [23:0] largest_step,
    output reg [15:0] paid_samples,
    output wire [127:0] snap_units,
    output wire [191:0] snap_amounts,
    output wire [47:0] sample_amount
);
    reg [31:0] totals [0:3];
    reg [47:0] charges [0:3];
    reg [23:0] peak [0:3];
    reg [15:0] productive [0:3];
    reg [3:0] clipped;
    reg [3:0] cap_crossed;
    reg [32:0] next_units;
    reg [39:0] sample_amount_calc;
    reg [48:0] next_amount;
    wire [47:0] sample_amount_w;
    integer i;

    assign snap_units = {totals[3], totals[2], totals[1], totals[0]};
    assign snap_amounts = {charges[3], charges[2], charges[1], charges[0]};
    assign sample_amount = sample_amount_w;

    always @* begin
        units = totals[bay];
        amount = charges[bay];
        largest_step = peak[bay];
        paid_samples = productive[bay];
        arithmetic_limited = clipped[bay];
        cap_reached = cap_crossed[bay];
        if (units > {8'b0, cap}) begin
            cap_excess = units - {8'b0, cap};
        end else begin
            cap_excess = 0;
        end

        next_units = {1'b0, units} + {9'b0, delta};
        sample_amount_calc = delta * price;
        next_amount = {1'b0, amount} + {9'b0, sample_amount_calc};
        cap_report = !cap_crossed[bay] && next_units >= {9'b0, cap};
    end
    assign sample_amount_w = bill_sample ? sample_amount_calc[47:0] : 48'b0;

    always @(posedge clk) begin
        if (rst) begin
            clipped <= 0;
            cap_crossed <= 0;
            for (i = 0; i < 4; i = i + 1) begin
                totals[i] <= 0;
                charges[i] <= 0;
                peak[i] <= 0;
                productive[i] <= 0;
            end
        end else if (opened) begin
            totals[bay] <= 0;
            charges[bay] <= 0;
            peak[bay] <= 0;
            productive[bay] <= 0;
            clipped[bay] <= 1'b0;
            cap_crossed[bay] <= 1'b0;
        end else if (bill_sample) begin
            totals[bay] <= next_units[32] ? 32'hffffffff : next_units[31:0];
            charges[bay] <= next_amount[48] ? 48'hffffffffffff : next_amount[47:0];
            if (next_units[32] || next_amount[48]) begin
                clipped[bay] <= 1'b1;
            end
            if (cap_report) begin
                cap_crossed[bay] <= 1'b1;
            end
            if (delta > largest_step) begin
                peak[bay] <= delta;
            end
            if (delta != 0 && paid_samples != 16'hffff) begin
                productive[bay] <= paid_samples + 1'b1;
            end
        end
    end
endmodule
