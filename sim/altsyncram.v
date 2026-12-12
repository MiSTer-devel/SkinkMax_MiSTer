// SPDX-License-Identifier: GPL-3.0-or-later
// altsyncram.v -- Altera's altsyncram, for simulation: only what
// sys/sd_card.sv asks of it.  BIDIR_DUAL_PORT, both ports the same width,
// addresses and write data registered on their port's clock, outputs not
// (outdata_reg UNREGISTERED): a port's q is the word at the address it
// registered, a write to it showing at once (NEW_DATA_NO_NBE_READ).  Other
// settings are refused, not guessed at.
module altsyncram #(
    parameter address_reg_b = "CLOCK1",
    parameter clock_enable_input_a = "BYPASS",
    parameter clock_enable_input_b = "BYPASS",
    parameter clock_enable_output_a = "BYPASS",
    parameter clock_enable_output_b = "BYPASS",
    parameter indata_reg_b = "CLOCK1",
    parameter intended_device_family = "Cyclone V",
    parameter lpm_type = "altsyncram",
    parameter numwords_a = 2048,
    parameter numwords_b = 2048,
    parameter operation_mode = "BIDIR_DUAL_PORT",
    parameter outdata_aclr_a = "NONE",
    parameter outdata_aclr_b = "NONE",
    parameter outdata_reg_a = "UNREGISTERED",
    parameter outdata_reg_b = "UNREGISTERED",
    parameter power_up_uninitialized = "FALSE",
    parameter read_during_write_mode_port_a = "NEW_DATA_NO_NBE_READ",
    parameter read_during_write_mode_port_b = "NEW_DATA_NO_NBE_READ",
    parameter width_a = 8,
    parameter widthad_a = 11,
    parameter widthad_b = 11,
    parameter width_b = 8,
    parameter width_byteena_a = 1,
    parameter width_byteena_b = 1,
    parameter wrcontrol_wraddress_reg_b = "CLOCK1"
)(
    input                  clock0, clock1,
    input  [widthad_a-1:0] address_a,
    input  [widthad_b-1:0] address_b,
    input  [width_a-1:0]   data_a,
    input  [width_b-1:0]   data_b,
    input                  wren_a, wren_b,
    output [width_a-1:0]   q_a,
    output [width_b-1:0]   q_b,
    input aclr0, aclr1, addressstall_a, addressstall_b, byteena_a, byteena_b,
    input clocken0, clocken1, clocken2, clocken3, rden_a, rden_b,
    output eccstatus
);
    initial begin
        if (operation_mode != "BIDIR_DUAL_PORT" || width_a != width_b || numwords_a != numwords_b
            || outdata_reg_a != "UNREGISTERED" || outdata_reg_b != "UNREGISTERED") begin
            $display("altsyncram.v: a setting this model doesn't do");
            $finish;
        end
    end
    reg [width_a-1:0] mem [0:numwords_a-1];
    reg [widthad_a-1:0] ra;
    reg [widthad_b-1:0] rb;
    always @(posedge clock0) begin
        ra <= address_a;
        if (wren_a) mem[address_a] <= data_a;
    end
    always @(posedge clock1) begin
        rb <= address_b;
        if (wren_b) mem[address_b] <= data_b;
    end
    assign q_a = mem[ra];
    assign q_b = mem[rb];
    assign eccstatus = 1'b0;
endmodule
