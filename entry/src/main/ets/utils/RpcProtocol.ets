export const VPN_RPC_DESCRIPTOR: string = 'dev.gelis.wglink.VpnService';

export enum VpnRpcCode {
  START_TUNNEL = 1,
  STOP_TUNNEL = 2,
  GET_STATS = 3,
  TRIGGER_RECONNECT = 4,
  PING = 5,
}

export interface RpcActionResult {
  ok: boolean;
  error: string;
}
