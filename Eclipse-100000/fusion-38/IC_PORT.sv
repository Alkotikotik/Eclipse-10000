//this is an interface, i wanted to use it for a while because its really cool
//Basically its a struct for wires, i decl but of signals and then can decp
//them in bundles, hopefully that would be useful.
interface IC_PORT;
    logic [0:0]  req, req_awck;
    logic [25:0] req_line;
    logic [4:0]  req_id;

    logic [0:0]  rsp_vld, rsp_last; //rsp my man long time no see
    logic [2:0]  rsp_beat; //0-7
    logic [4:0]  rsp_id;
    logic [63:0] rsp_data;

    modport client (
        output req, req_line, req_id,
        input  req_awck, rsp_vld, rsp_last, rsp_id, rsp_data, rsp_beat
    );

    modport arb (
        input  req, req_line, req_id,
        output req_awck, rsp_vld, rsp_last, rsp_id, rsp_data, rsp_beat
    );
endinterface
