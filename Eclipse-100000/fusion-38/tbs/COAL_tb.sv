module tb;
    //okay imma be crystal honest right here, i used to just ask claude to
    //write a tbs and test modules for me so yeah i am guilty of that. But
    //i will try to write tbs myself from that point on
    //Command
    //***erilator --binary --timing --trace -Wno-fatal -Wno-lint -Wno-style --top-module tb --Mdir /tmp/coal COAL.sv tbs/COAL_tb.sv && /tmp/coal/Vtb
    logic clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    logic [31:0] ras [0:15];
    logic [13:0] imm14;
    logic [11:0] mem_msk;
    logic [2:0]  mem_op;
    logic [31:0] mem_data [0:15];

    logic [4:0]  mem_PACK;
    logic [5:0]  mem_rd;
    logic [1:0]  mem_slot;
    logic [0:0]  new_mem;

    logic [15:0] served;
    logic Q_Q_full;

    logic COAL_awck = 1; //for now
    logic [25:0] cyc_line;

    logic COAL_vld;
    logic [11:0] COAL_lmsk;
    logic [3:0]  COAL_addrlo [0:15];
    logic COAL_last;
    logic [2:0]  COAL_op;
    logic [31:0] COAL_data [0:15];
    logic [4:0]  COAL_PACK;
    logic [5:0]  COAL_rd;
    logic [1:0]  COAL_slot;
    logic [15:0] COAL_we;

    COAL dut(.*);

    always @(negedge clk) begin
        if (COAL_vld) $display("t=%4t line=%h lmsk=%b last=%b", $time, cyc_line, COAL_lmsk, COAL_last);
    end

    initial begin
        $dumpfile("/tmp/wave.vcd"); //i love /tmp
        $dumpvars;

        repeat (3) @(negedge clk);
            rst_n = 1;
            @(negedge clk);
            for (int i = 0; i < 12; i++) begin
                ras[i] = 67 * (i/4) + 1000;
            end
            imm14 = 9234;
            mem_msk = 12'hFFF;

            new_mem = 1;
            @(negedge clk);
            new_mem = 0;

        repeat (16) @(negedge clk);
            @(negedge clk);
            for (int i = 0; i < 12; i++) begin
                ras[i] = i * 798;
            end
            imm14 = 472;
            mem_msk = 12'hFAF;

            new_mem = 1;
            @(negedge clk);
            new_mem = 0;
        repeat (32) @(negedge clk);
        $finish;

    end
endmodule
