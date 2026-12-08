// Skink Max: the video timing, 640x480 at 60 Hz (VGA: 800x525 per frame,
// negative syncs), from a 25 MHz pixel clock. MiSTer's scaler takes it to
// HDMI.
//
// Bring-up step 1 has no framebuffer yet. The screen is a plain colour that
// says what the CPU is doing: black while it waits in reset for a program,
// dark blue once it runs. It also gives the OSD a picture to sit on.

module skinkmax_video
(
	input            clk,       // 25 MHz, one pixel a clock
	input            running,   // from the CPU's clock domain

	output reg       hblank,
	output reg       vblank,
	output reg       hsync,
	output reg       vsync,
	output reg [7:0] r,
	output reg [7:0] g,
	output reg [7:0] b
);

reg [9:0] h, v;
reg [1:0] running_s;

always @(posedge clk) begin
	running_s <= {running_s[0], running};

	h <= h == 10'd799 ? 10'd0 : h + 1'd1;
	if (h == 10'd799) v <= v == 10'd524 ? 10'd0 : v + 1'd1;

	hblank <= h >= 10'd640;
	vblank <= v >= 10'd480;
	hsync  <= !(h >= 10'd656 && h < 10'd752);
	vsync  <= !(v >= 10'd490 && v < 10'd492);

	r <= 0;
	g <= 0;
	b <= running_s[1] ? 8'd96 : 8'd0;
end

endmodule
