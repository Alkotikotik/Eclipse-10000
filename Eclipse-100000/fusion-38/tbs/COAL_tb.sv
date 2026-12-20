module tb
    //okay imma be crystal honest right here, i used to just ask claude to
    //write a tbs and test modules for me so yeah i am guilty of that. But
    //i will try to write tbs myself from that point on
    logic clk = 0, rst_n = 0;
    always #5 clk = ~clk

    logic clk,
    logic rst_n,

    logic [31:0] ras [0:11],
    logic [13:0] imm14,
    logic [11:0] mem_msk,
    logic [1:0]  mem_op, //DC/ARNA/UC/PCIe
    logic [31:0] mem_data [0:11], //for stores

    logic [4:0]  mem_PACK,
    logic [5:0]  mem_rd,
    logic [0:0]  new_mem,

    logic [11:0] served, //whether served to line or not yet
    logic Q_Q_full,

    logic [25:0] cyc_line //outputs one line per cycle

    COAL dut(.*);

    always @(negedge clk) begin
        $display("t=%4t served=%b line=%h tQ=%0d", $time, served, cyc_line, dut.Q_tQ);
    end

    initial begin
        $dumpfile("/tmp/wave.vcd");
        $dumpvars;
        repeat (3) @(negedge clk);
        rst_n = 1;
        @(negedge clk);

        new_mem = 1;
        @(negedge clk);
        new_mem = 0;

        repeat (32) @(negedge clk);
        $finish;

    end
endmodule
