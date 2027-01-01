module tb;
    logic clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    logic        MM_KURV_new = 0, MM_UNIF_new = 0, MM_CODE_new = 0, MM_new_lch = 0, MM_DC_clr = 0, UC_rdy = 1;
    logic [71:0] MM_KURV_data [0:1] = '{default: 0};
    logic [23:0] MM_KURV_CONF = 0;
    logic [4:0]  MM_UNIF_addr = 0, MM_ARNA_size = 4;
    logic [31:0] MM_UNIF_data = 0, MM_ln = 0;
    logic [25:0] MM_CODE_data = 0;
    logic [22:0] MM_PC_lch = 0;
    logic [15:0] MM_lch_msk = 16'hFFFF;
    logic        MM_lch_awck, MM_SAM_chillin;

    IC_PORT IC_UC();
    DC_PORT DC_UC();

    ATOM dut (.*, .cyc_line(), .COAL_vld(), .COAL_lmsk(), .COAL_we(), .COAL_data(), .COAL_addrlo(), .COAL_last(),
            .COAL_op(), .COAL_PACK(), .COAL_rd(), .COAL_slot(), .COAL_memsz());

    always @(negedge clk) begin
        if (dut.GA_vld) begin
            $display("%h", dut.GA_data[4][31:0]);
        end
    end

    initial begin
        //hopefully i wouldn't need waveforms for this...
        repeat (15) @(negedge clk);
            rst_n = 1;

        repeat (16) @(negedge clk);
            MM_new_lch = 1'b1;
            MM_PC_lch  = 16'head;

        repeat (17) @(negedge clk)

        repeat (1024) @(negedge clk);
        $finish;
    end

endmodule
